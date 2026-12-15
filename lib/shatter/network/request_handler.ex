defmodule Shatter.Network.RequestHandler do
  @moduledoc """
  One process per client message that needs work, started by the listener.

    * DHCPDISCOVER starts an *exchange*: the handler registers under `key/1`
      (the client's hardware address) with the exchange's xid as the value,
      sends an OFFER and waits for the client's REQUEST (SELECTING).
    * Every other message (a REQUEST with no exchange waiting for it, DECLINE,
      RELEASE, INFORM) is handled *one-shot*: answered from the store, then the
      process stops. One-shot handlers do not register.

  ## One exchange per client

  A client has at most one exchange on a node. The listener hands every
  DISCOVER from a client with an exchange to that exchange's handler:

    * the same xid is a retransmission: the OFFER is sent again;
    * a new xid *supersedes* the exchange: the client started over, so the
      handler takes the new xid and makes a new offer (normally the same
      address, found by `Shatter.Allocator.allocate/3` as the client's active
      lease). The superseded exchange ends without withdrawing its offer,
      which the new one has just made again.

  A REQUEST goes to the exchange only if it carries the exchange's xid. A
  REQUEST for a superseded exchange is handled like one with no exchange
  waiting (SELECTING after the exchange ended), and the newest exchange keeps
  the client.

  The listener hands a packet to an exchange with `route/2`, a plain message
  (`{:discover, packet}` or `{:request, packet}`). When the exchange ends, the
  handler unregisters and then drains those messages from its mailbox, so a
  packet routed here just before that is not lost: a DISCOVER starts the
  client's next exchange in this process, a REQUEST is answered as one with
  no exchange waiting.

  Running several exchanges for one client side by side would only make them
  contend for the same lease record. Allocations for one client on different
  nodes (every node answers a broadcast DISCOVER) are serialised by the
  allocator's per-MAC lock instead.

  Lease decisions are made by `Shatter.Allocator`, each in one transaction.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Shatter.{Allocator, DHCP.Packet, DHCP.Reply, Pool, Store, Telemetry}

  @default_timeout 30_000
  @zero {0, 0, 0, 0}

  # Message types that go to a client's exchange when it has one, and all
  # message types a handler acts on.
  @exchange_types [:discover, :request]
  @handled_types [:discover, :request, :decline, :release, :inform]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Message types the listener routes to a client's exchange in progress."
  @spec exchange_types() :: [Packet.message_type()]
  def exchange_types, do: @exchange_types

  @doc "Message types a handler acts on; the listener drops the rest."
  @spec handled_types() :: [Packet.message_type()]
  def handled_types, do: @handled_types

  @doc """
  Hands a DISCOVER or REQUEST to the exchange in progress in `pid`.
  """
  @spec route(pid(), map()) :: :ok
  def route(pid, packet) do
    type = Packet.message_type(packet)
    true = type in @exchange_types
    send(pid, {type, packet})
    :ok
  end

  @doc """
  Registry key of the client's exchange: its hardware address. The registered
  value is the xid of the exchange in progress.
  """
  @spec key(map()) :: binary()
  def key(packet), do: trim_chaddr(packet)

  @impl true
  def init(opts) do
    packet = Keyword.fetch!(opts, :packet)
    handler_registry = Keyword.get(opts, :handler_registry, Shatter.Network.HandlerRegistry)

    state = %{
      socket: Keyword.fetch!(opts, :socket),
      client: Keyword.fetch!(opts, :client),
      packet: packet,
      registry: handler_registry,
      lease: nil,
      pool: nil,
      offer: nil,
      timeout:
        Keyword.get(
          opts,
          :timeout,
          Application.get_env(:shatter, :dhcp_handler_timeout, @default_timeout)
        ),
      server_ip: Keyword.get(opts, :server_ip, @zero),
      reply_to_sender: Keyword.get(opts, :reply_to_sender, false)
    }

    # Every log line of this exchange carries the client's MAC and this node;
    # `ip` is added once the address is known (see put_ip/1).
    Logger.metadata(mac: Telemetry.format_mac(trim_chaddr(packet)), node: node())
    type = Packet.message_type(packet)
    Logger.debug("DHCP: #{type_name(type)} received, xid #{packet.xid}")

    if type != :discover do
      {:ok, state, {:continue, :one_shot}}
    else
      case Registry.register(handler_registry, key(packet), packet.xid) do
        {:ok, _} ->
          {:ok, state, {:continue, :send_offer}}

        # The client has an exchange already (the listener raced it): that
        # exchange takes this DISCOVER.
        {:error, {:already_registered, pid}} ->
          route(pid, packet)
          :ignore
      end
    end
  end

  @impl true
  def handle_continue(:send_offer, state) do
    discover = state.packet

    with {:ok, pool} <- Store.find_pool_for_giaddr(discover.giaddr),
         {:ok, lease} <-
           Allocator.allocate(trim_chaddr(discover), pool, [
             {:requested_ip, ip_option(discover, 50)} | client_opts(discover)
           ]) do
      put_ip(lease.ip)
      # A superseded exchange offered another address (the client moved to
      # another network, say): that offer is withdrawn, not left to lapse.
      if state.lease && state.lease.ip != lease.ip, do: withdraw_offer(state)
      offer = Reply.offer(discover, lease, pool, state.server_ip)
      send_reply(state, discover, offer)
      Logger.info("DHCP: OFFER sent")

      Logger.debug(
        "DHCP: offered from pool #{inspect(pool.id)}, xid #{discover.xid}, lease until #{lease.expires_at}"
      )

      {:noreply, %{state | lease: lease, pool: pool, offer: offer}, state.timeout}
    else
      {:error, :no_pool} ->
        Logger.debug("DHCP: no pool for giaddr #{:inet.ntoa(discover.giaddr)}; DISCOVER ignored")
        finish(state)

      {:error, reason} ->
        Logger.warning("DHCP handler: no offer for xid #{discover.xid}: #{inspect(reason)}")
        finish(state)
    end
  end

  def handle_continue(:one_shot, state) do
    handle_message(Packet.message_type(state.packet), state.packet, state)
    {:stop, :normal, state}
  end

  # A retransmitted DISCOVER means the client never saw our OFFER: send it again.
  @impl true
  def handle_info({:discover, %{xid: xid} = discover}, %{packet: %{xid: xid}} = state) do
    send_reply(state, discover, state.offer)
    Logger.debug("DHCP: DISCOVER retransmitted, OFFER resent")
    {:noreply, state, state.timeout}
  end

  # A DISCOVER with a new xid: the client started over. Its new exchange
  # supersedes this one, in this process: the current offer is not withdrawn,
  # since allocating again finds it as the client's active lease and offers it
  # again. From now on the listener routes only the new xid's REQUEST here.
  def handle_info({:discover, discover}, state) do
    Logger.debug(
      "DHCP: DISCOVER with new xid #{discover.xid}; exchange for xid #{state.packet.xid} superseded"
    )

    {_, _} = Registry.update_value(state.registry, key(discover), fn _ -> discover.xid end)
    {:noreply, %{state | packet: discover}, {:continue, :send_offer}}
  end

  # A REQUEST for a superseded exchange, sent here before the listener saw the
  # new xid: answered as a REQUEST with no exchange waiting would be. This
  # exchange goes on.
  def handle_info({:request, %{xid: xid} = request}, %{packet: %{xid: current}} = state)
      when xid != current do
    handle_message(:request, request, state)
    {:noreply, state, state.timeout}
  end

  # SELECTING: the REQUEST that answers our OFFER.
  def handle_info({:request, request}, state) do
    cond do
      not addressed_to_us?(request, state.server_ip) ->
        # The client accepted another server's offer: ours is declined
        # (RFC 2131 §3.1 step 4), so free the address. Unless that server is
        # a peer, which offered the same record and is about to bind it: in a
        # cluster the offer is left to lapse (see Allocator.withdraw_offer/2).
        Logger.debug("DHCP: client chose server #{:inet.ntoa(ip_option(request, 54))}")
        withdraw_offer(state)

      requested_ip(request) != state.lease.ip ->
        nak(
          state,
          request,
          "requested #{:inet.ntoa(requested_ip(request))}, not the offered address"
        )

      true ->
        grant(
          state,
          request,
          state.pool,
          Allocator.bind(trim_chaddr(request), state.lease.ip, state.pool, client_opts(request))
        )
    end

    finish(state)
  end

  def handle_info(:timeout, state) do
    Logger.debug("DHCP: no REQUEST within #{state.timeout} ms; exchange ended")
    withdraw_offer(state)
    finish(state)
  end

  def handle_info(_message, state), do: {:noreply, state, state.timeout}

  # ── One-shot messages ──────────────────────────────────────────────────────

  # A REQUEST with no exchange waiting for it. RFC 2131 §4.3.2 tells the client
  # states apart by option 54 (server id), option 50 (requested IP) and ciaddr.
  defp handle_message(:request, request, state) do
    server_id = ip_option(request, 54)
    requested = ip_option(request, 50)

    cond do
      # SELECTING, but the client chose another server.
      server_id != nil and server_id != state.server_ip ->
        Logger.debug("DHCP: REQUEST for server #{:inet.ntoa(server_id)} ignored")

      # RENEWING (unicast) or REBINDING (broadcast): extend the lease on ciaddr.
      # A non-zero ciaddr decides the state (RFC 2131 table 4), even if the
      # client also sent options 50 and 54, as some do.
      request.ciaddr != @zero ->
        put_ip(request.ciaddr)
        renew(state, request)

      # SELECTING after our exchange ended (timed out), or INIT-REBOOT: the
      # client asks for `requested` on the network giaddr identifies.
      requested != nil ->
        put_ip(requested)
        confirm(state, request, requested)

      true ->
        Logger.debug("DHCP: REQUEST with neither requested IP nor ciaddr ignored")
    end
  end

  # §4.3.3: the client found the address in use; it is held as :declined so it
  # is not offered again for a lease duration (see Shatter.Allocator).
  defp handle_message(:decline, decline, state) do
    mac = trim_chaddr(decline)

    with true <- ip_option(decline, 54) in [nil, state.server_ip],
         ip when ip != nil <- ip_option(decline, 50),
         _ = put_ip(ip),
         {:ok, pool} <- Store.find_pool_for_ip(ip),
         {:ok, _} <- Allocator.decline(mac, ip, pool) do
      Logger.warning(
        "DHCP: #{Telemetry.format_mac(mac)} declined #{:inet.ntoa(ip)} (in use on the network); withheld for #{pool.lease_duration_seconds} s"
      )
    else
      other -> Logger.debug("DHCP: DECLINE ignored: #{inspect(other)}")
    end
  end

  # §4.3.4: the client gives its address back; no reply.
  defp handle_message(:release, release, state) do
    put_ip(release.ciaddr)

    with true <- ip_option(release, 54) == state.server_ip,
         {:ok, _} <- Allocator.release(trim_chaddr(release), release.ciaddr) do
      Logger.info("DHCP: RELEASE, address freed")
    else
      other -> Logger.debug("DHCP: RELEASE ignored: #{inspect(other)}")
    end
  end

  # §4.3.5: the client has an address already and wants configuration only.
  defp handle_message(:inform, inform, state) do
    put_ip(inform.ciaddr)

    case inform_pool(inform) do
      {:ok, pool} ->
        send_reply(state, inform, Reply.inform_ack(inform, pool, state.server_ip))
        Logger.info("DHCP: INFORM answered")

      {:error, reason} ->
        Logger.debug("DHCP: INFORM ignored: #{inspect(reason)}")
    end
  end

  defp handle_message(_type, _packet, _state), do: :ok

  # INIT-REBOOT (§4.3.2): NAK an address on the wrong subnet for the client's
  # network, or held by someone else. An address on the right subnet but outside
  # our range may belong to another server on the segment (split scope): stay
  # silent, as we do when we have no record of the client.
  defp confirm(state, request, ip) do
    with {:ok, pool} <- Store.find_pool_for_giaddr(request.giaddr) do
      cond do
        not Pool.same_subnet?(pool, ip) ->
          nak(state, request, "address is not on the subnet of pool #{inspect(pool.id)}")

        not Pool.contains?(pool, ip) ->
          Logger.debug("DHCP: requested address is outside our range; REQUEST ignored")

        true ->
          grant(
            state,
            request,
            pool,
            Allocator.renew(trim_chaddr(request), ip, pool, client_opts(request))
          )
      end
    end
  end

  # The pool is found from the address, not giaddr: a RENEWING client behind a
  # relay unicasts straight to us with giaddr 0.
  defp renew(state, request) do
    with {:ok, pool} <- Store.find_pool_for_ip(request.ciaddr) do
      grant(
        state,
        request,
        pool,
        Allocator.renew(trim_chaddr(request), request.ciaddr, pool, client_opts(request))
      )
    end
  end

  # ACK what the allocator granted, NAK an address held for someone else, and
  # stay silent when we have no record of the client.
  defp grant(state, request, pool, {:ok, lease}) do
    send_reply(state, request, Reply.ack(request, lease, pool, state.server_ip))
    Logger.info("DHCP: ACK sent")

    Logger.debug(
      "DHCP: bound in pool #{inspect(pool.id)} until #{lease.expires_at}, xid #{request.xid}"
    )
  end

  defp grant(state, request, _pool, {:error, :taken}),
    do: nak(state, request, "address is held for another client")

  defp grant(state, request, _pool, {:error, :no_pool}),
    do: nak(state, request, "the pool was deleted")

  defp grant(_state, _request, _pool, {:error, :not_found}),
    do: Logger.debug("DHCP: no record of this client on the address; REQUEST ignored")

  defp grant(_state, request, _pool, {:error, reason}),
    do: Logger.warning("DHCP handler: REQUEST for xid #{request.xid} failed: #{inspect(reason)}")

  defp nak(state, request, why) do
    send_reply(state, request, Reply.nak(request, state.server_ip))
    Logger.info("DHCP: NAK sent: #{why}")
  end

  defp inform_pool(%{giaddr: @zero, ciaddr: ciaddr}) do
    # A client on our own segment with an address outside every pool still
    # gets the local network's configuration.
    with {:error, :no_pool} <- Store.find_pool_for_ip(ciaddr),
         do: Store.find_pool_for_giaddr(@zero)
  end

  defp inform_pool(%{giaddr: giaddr}), do: Store.find_pool_for_giaddr(giaddr)

  # ── Helpers ────────────────────────────────────────────────────────────────

  # Ends the exchange. It unregisters first, so the listener starts a new
  # handler for whatever the client sends next, then drains what the listener
  # routed here (route/2) before that, which would otherwise be lost with the
  # process: a DISCOVER starts the client's next exchange in this process
  # (e.g. a client that DISCOVERs again right after its ACK), a REQUEST is
  # answered as one with no exchange waiting.
  defp finish(state) do
    Registry.unregister(state.registry, key(state.packet))

    receive do
      {:discover, discover} ->
        case Registry.register(state.registry, key(discover), discover.xid) do
          {:ok, _} ->
            {:noreply, %{state | packet: discover, lease: nil, pool: nil, offer: nil},
             {:continue, :send_offer}}

          {:error, {:already_registered, pid}} ->
            route(pid, discover)
            finish(state)
        end

      {:request, request} ->
        handle_message(:request, request, state)
        finish(state)
    after
      0 -> {:stop, :normal, state}
    end
  end

  defp withdraw_offer(%{lease: %{ip: ip}, packet: discover}) do
    case Allocator.withdraw_offer(trim_chaddr(discover), ip) do
      :ok ->
        Logger.debug("DHCP: offer withdrawn")

      :shared ->
        Logger.debug("DHCP: offer may be shared with other nodes; left to lapse")

      {:error, reason} ->
        Logger.warning("DHCP: could not withdraw offer of #{:inet.ntoa(ip)}: #{inspect(reason)}")
    end
  end

  defp withdraw_offer(_state), do: :ok

  defp addressed_to_us?(request, server_ip), do: ip_option(request, 54) in [nil, server_ip]

  defp requested_ip(request), do: ip_option(request, 50) || request.yiaddr

  # Options 50 and 54 decode to a tuple only when they are 4 bytes long.
  defp ip_option(packet, code) do
    case List.keyfind(packet.options, code, 0) do
      {^code, {_, _, _, _} = ip} -> ip
      _ -> nil
    end
  end

  defp client_opts(packet) do
    [hostname: binary_option(packet, 12), client_id: binary_option(packet, 61)]
  end

  defp binary_option(packet, code) do
    case List.keyfind(packet.options, code, 0) do
      {^code, value} when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  # With :reply_to_sender (a listener option for the test suite) the reply
  # goes back where the request came from.
  defp send_reply(state, request, reply) do
    {ip, port} =
      if state.reply_to_sender, do: state.client, else: Reply.destination(request, reply)

    :gen_udp.send(state.socket, ip, port, Packet.serialize(reply))
  end

  # `hlen` comes off the wire; clamp it so a bogus value can't raise.
  defp trim_chaddr(%{chaddr: chaddr, hlen: hlen}),
    do: binary_part(chaddr, 0, min(hlen, byte_size(chaddr)))

  defp put_ip({_, _, _, _} = ip), do: Logger.metadata(ip: to_string(:inet.ntoa(ip)))

  defp type_name(nil), do: "message without a known type"
  defp type_name(type), do: type |> Atom.to_string() |> String.upcase()
end
