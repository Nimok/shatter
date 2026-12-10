defmodule Shatter.Network.RequestHandler do
  @moduledoc """
  One process per client message that needs work, started by the listener.

    * DHCPDISCOVER starts an *exchange*: the handler registers under `key/1`,
      sends an OFFER and waits for the client's REQUEST (SELECTING).
    * Every other message (a REQUEST with no exchange waiting for it, DECLINE,
      RELEASE, INFORM) is handled *one-shot*: answered from the store, then the
      process stops. One-shot handlers do not register.

  Lease decisions are made by `Shatter.Allocator`, each in one transaction.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Shatter.{Allocator, DHCP.Packet, DHCP.Reply, Pool, Store, Telemetry}

  @default_timeout 30_000
  @zero {0, 0, 0, 0}

  @discover 1
  @request 3
  @decline 4
  @release 7
  @inform 8

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Registry key for the exchange a packet belongs to. `xid` is chosen by the
  client, so it is only unique together with the client's hardware address.
  """
  @spec key(map()) :: {non_neg_integer(), binary()}
  def key(packet), do: {packet.xid, trim_chaddr(packet)}

  @impl true
  def init(opts) do
    packet = Keyword.fetch!(opts, :packet)
    handler_registry = Keyword.get(opts, :handler_registry, Shatter.Network.HandlerRegistry)

    state = %{
      socket: Keyword.fetch!(opts, :socket),
      client: Keyword.fetch!(opts, :client),
      packet: packet,
      lease: nil,
      pool: nil,
      offer: nil,
      timeout:
        Keyword.get(
          opts,
          :timeout,
          Application.get_env(:shatter, :dhcp_handler_timeout, @default_timeout)
        ),
      server_ip: Keyword.get(opts, :server_ip, @zero)
    }

    # Every log line of this exchange carries the client's MAC and this node;
    # `ip` is added once the address is known (see put_ip/1).
    Logger.metadata(mac: Telemetry.format_mac(trim_chaddr(packet)), node: node())
    Logger.debug("DHCP: #{type_name(message_type(packet))} received, xid #{packet.xid}")

    cond do
      message_type(packet) != @discover ->
        {:ok, state, {:continue, :one_shot}}

      match?({:ok, _}, Registry.register(handler_registry, key(packet), :handler)) ->
        {:ok, state, {:continue, :send_offer}}

      true ->
        # Another handler owns this exchange already (a retransmission raced it).
        :ignore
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
        {:stop, :normal, state}

      {:error, reason} ->
        Logger.warning("DHCP handler: no offer for xid #{discover.xid}: #{inspect(reason)}")
        {:stop, :normal, state}
    end
  end

  def handle_continue(:one_shot, state) do
    handle_message(message_type(state.packet), state.packet, state)
    {:stop, :normal, state}
  end

  # A retransmitted DISCOVER means the client never saw our OFFER: send it again.
  @impl true
  def handle_cast({:discover, discover}, state) do
    send_reply(state, discover, state.offer)
    Logger.debug("DHCP: DISCOVER retransmitted, OFFER resent")
    {:noreply, state, state.timeout}
  end

  # SELECTING: the REQUEST that answers our OFFER.
  def handle_cast({:request, request}, state) do
    cond do
      not addressed_to_us?(request, state.server_ip) ->
        # The client accepted another server's offer: ours is declined
        # (RFC 2131 §3.1 step 4), so free the address.
        Logger.debug(
          "DHCP: client chose server #{:inet.ntoa(ip_option(request, 54))}; offer withdrawn"
        )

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

    {:stop, :normal, state}
  end

  @impl true
  def handle_info(:timeout, state) do
    Logger.debug("DHCP: no REQUEST within #{state.timeout} ms; exchange ended, offer withdrawn")
    withdraw_offer(state)
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state, state.timeout}

  # ── One-shot messages ──────────────────────────────────────────────────────

  # A REQUEST with no exchange waiting for it. RFC 2131 §4.3.2 tells the client
  # states apart by option 54 (server id), option 50 (requested IP) and ciaddr.
  defp handle_message(@request, request, state) do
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
  defp handle_message(@decline, decline, state) do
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
  defp handle_message(@release, release, state) do
    put_ip(release.ciaddr)

    with true <- ip_option(release, 54) == state.server_ip,
         {:ok, _} <- Allocator.release(trim_chaddr(release), release.ciaddr) do
      Logger.info("DHCP: RELEASE, address freed")
    else
      other -> Logger.debug("DHCP: RELEASE ignored: #{inspect(other)}")
    end
  end

  # §4.3.5: the client has an address already and wants configuration only.
  defp handle_message(@inform, inform, state) do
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

  defp withdraw_offer(%{lease: %{ip: ip}, packet: discover}) do
    case Allocator.withdraw_offer(trim_chaddr(discover), ip) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("DHCP: could not withdraw offer of #{:inet.ntoa(ip)}: #{inspect(reason)}")
    end
  end

  defp withdraw_offer(_state), do: :ok

  defp addressed_to_us?(request, server_ip), do: ip_option(request, 54) in [nil, server_ip]

  defp requested_ip(request), do: ip_option(request, 50) || request.yiaddr

  defp message_type(%{options: options}) do
    case List.keyfind(options, 53, 0) do
      {53, type} -> type
      nil -> nil
    end
  end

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

  defp send_reply(state, request, reply) do
    data = Packet.serialize(reply)

    case state.client do
      # Loopback clients (the test suite) get the reply where they sent from.
      {{127, _, _, _} = ip, port} ->
        :gen_udp.send(state.socket, ip, port, data)

      _ ->
        {ip, port} = Reply.destination(request, reply)
        :gen_udp.send(state.socket, ip, port, data)
    end
  end

  # `hlen` comes off the wire; clamp it so a bogus value can't raise.
  defp trim_chaddr(%{chaddr: chaddr, hlen: hlen}),
    do: binary_part(chaddr, 0, min(hlen, byte_size(chaddr)))

  defp put_ip({_, _, _, _} = ip), do: Logger.metadata(ip: to_string(:inet.ntoa(ip)))

  defp type_name(@discover), do: "DISCOVER"
  defp type_name(@request), do: "REQUEST"
  defp type_name(@decline), do: "DECLINE"
  defp type_name(@release), do: "RELEASE"
  defp type_name(@inform), do: "INFORM"
  defp type_name(type), do: "message type #{inspect(type)}"
end
