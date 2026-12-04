defmodule Shatter.Network.RequestHandler do
  @moduledoc false

  use GenServer, restart: :temporary

  import Bitwise, only: [|||: 2]

  require Logger

  alias Shatter.{DHCP.Packet, Lease}

  @default_timeout 30_000
  @broadcast_flag 0x8000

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
    socket = Keyword.fetch!(opts, :socket)
    client = Keyword.fetch!(opts, :client)
    packet = Keyword.fetch!(opts, :packet)
    handler_registry = Keyword.get(opts, :handler_registry, Shatter.Network.HandlerRegistry)
    timeout = Keyword.get(opts, :timeout, Application.get_env(:shatter, :dhcp_handler_timeout, @default_timeout))
    server_ip = Keyword.get(opts, :server_ip, {0, 0, 0, 0})

    case Registry.register(handler_registry, key(packet), :handler) do
      {:ok, _} ->
        {:ok,
         %{socket: socket, client: client, packet: packet, lease: nil, pool: nil, offer: nil, timeout: timeout, server_ip: server_ip},
         {:continue, :send_offer}}

      {:error, {:already_registered, _}} ->
        {:stop, :normal}
    end
  end

  @impl true
  def handle_continue(:send_offer, state) do
    with {:ok, pool} <- Shatter.Store.find_pool_for_giaddr(state.packet.giaddr),
         {:ok, lease} <- Shatter.Allocator.allocate(trim_chaddr(state.packet), pool) do
      offer = state.packet |> build_offer(lease, pool, state.server_ip) |> Packet.serialize()
      reply(state, offer)
      {:noreply, %{state | lease: lease, pool: pool, offer: offer}, state.timeout}
    else
      {:error, :no_pool} ->
        {:stop, :normal, state}

      {:error, reason} ->
        Logger.warning("DHCP handler: no offer for xid #{state.packet.xid}: #{inspect(reason)}")
        {:stop, :normal, state}
    end
  end

  # A retransmitted DISCOVER means the client never saw our OFFER: send it again.
  @impl true
  def handle_cast({:discover, _packet}, state) do
    reply(state, state.offer)
    {:noreply, state, state.timeout}
  end

  def handle_cast({:request, request}, state) do
    cond do
      not addressed_to_us?(request, state.server_ip) ->
        # The client accepted another server's offer.
        {:stop, :normal, state}

      requested_ip(request) != state.lease.ip ->
        nak = state.packet |> build_nak(state.server_ip) |> Packet.serialize()
        reply(state, nak)
        {:stop, :normal, state}

      true ->
        bound = bind(state.lease, state.pool)
        :ok = Shatter.Store.update_lease(bound)
        ack = state.packet |> build_ack(bound, state.pool, state.server_ip) |> Packet.serialize()
        reply(state, ack)
        {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info(:timeout, state) do
    {:stop, :normal, state}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # A client that DISCOVERs again while its lease is still bound (reboot, failed
  # renewal) is offered that same lease, so :bound is accepted as well as :offered.
  # Either way the lease runs from the ACK: option 51 promised the client a full
  # lease_duration_seconds from now, so expires_at must not end sooner.
  defp bind(%Lease{state: :bound} = lease, pool), do: start_clock(lease, pool)

  defp bind(%Lease{} = lease, pool) do
    {:ok, bound} = Lease.transition(lease, :bound)
    start_clock(bound, pool)
  end

  defp start_clock(lease, pool),
    do: %{lease | expires_at: DateTime.add(DateTime.utc_now(), pool.lease_duration_seconds, :second)}

  defp addressed_to_us?(request, server_ip) do
    case List.keyfind(request.options, 54, 0) do
      {54, ^server_ip} -> true
      {54, _other} -> false
      nil -> true
    end
  end

  defp requested_ip(request) do
    case List.keyfind(request.options, 50, 0) do
      {50, ip} -> ip
      nil -> request.yiaddr
    end
  end

  defp reply(state, data) do
    {client_ip, client_port} = state.client
    send_packet(state.socket, client_ip, client_port, state.packet.giaddr, data)
  end

  defp send_packet(socket, {127, _, _, _} = client_ip, client_port, _giaddr, data),
    do: :gen_udp.send(socket, client_ip, client_port, data)

  defp send_packet(socket, _client_ip, _client_port, {0, 0, 0, 0}, data),
    do: :gen_udp.send(socket, {255, 255, 255, 255}, 68, data)

  defp send_packet(socket, _client_ip, _client_port, giaddr, data),
    do: :gen_udp.send(socket, giaddr, 67, data)

  # `hlen` comes off the wire; clamp it so a bogus value can't raise.
  defp trim_chaddr(%{chaddr: chaddr, hlen: hlen}), do: binary_part(chaddr, 0, min(hlen, byte_size(chaddr)))

  defp build_offer(discover, lease, pool, server_ip) do
    %{
      op: 2,
      htype: discover.htype,
      hlen: discover.hlen,
      hops: 0,
      xid: discover.xid,
      secs: 0,
      flags: discover.flags,
      ciaddr: {0, 0, 0, 0},
      yiaddr: lease.ip,
      siaddr: {0, 0, 0, 0},
      giaddr: discover.giaddr,
      chaddr: discover.chaddr,
      sname: "",
      file: "",
      options: [
        {53, 2},
        {1, pool.subnet_mask},
        {3, [pool.gateway]},
        {6, pool.dns_servers},
        {51, pool.lease_duration_seconds},
        {54, server_ip}
      ]
    }
  end

  defp build_ack(discover, lease, pool, server_ip) do
    offer = build_offer(discover, lease, pool, server_ip)
    %{offer | options: List.keyreplace(offer.options, 53, 0, {53, 5})}
  end

  # RFC 2131 §4.3.2: a NAK going through a relay must have the broadcast bit
  # set, because the client has no usable address yet.
  defp build_nak(discover, server_ip) do
    flags = if discover.giaddr == {0, 0, 0, 0}, do: discover.flags, else: discover.flags ||| @broadcast_flag

    %{
      op: 2,
      htype: discover.htype,
      hlen: discover.hlen,
      hops: 0,
      xid: discover.xid,
      secs: 0,
      flags: flags,
      ciaddr: {0, 0, 0, 0},
      yiaddr: {0, 0, 0, 0},
      siaddr: {0, 0, 0, 0},
      giaddr: discover.giaddr,
      chaddr: discover.chaddr,
      sname: "",
      file: "",
      options: [{53, 6}, {54, server_ip}]
    }
  end
end
