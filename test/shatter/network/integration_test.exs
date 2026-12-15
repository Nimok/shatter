defmodule Shatter.Network.IntegrationTest do
  use ExUnit.Case, async: false

  import Shatter.Test.Wait, only: [eventually: 1, eventually: 2]

  alias Shatter.Network.{HandlerSupervisor, Listener}
  alias Shatter.{DHCP.Packet, Pool, Store}

  @pool %Pool{
    id: :integration_pool,
    range_start: {10, 0, 0, 100},
    range_end: {10, 0, 0, 110},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 0, 0, 1},
    dns_servers: [{1, 1, 1, 1}, {8, 8, 8, 8}],
    lease_duration_seconds: 86_400,
    local: true
  }

  @mac_a <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x01>>
  @mac_b <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x02>>

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)
    # Offers start at range_start (next-fit cursor; see Shatter.Allocator).
    :ok = Shatter.Allocator.reset_cursor(@pool.id)

    n = System.unique_integer([:positive])
    sup_name = :"handler_sup_#{n}"
    reg_name = :"handler_reg_#{n}"

    start_supervised!({Registry, keys: :unique, name: reg_name})
    start_supervised!({HandlerSupervisor, [name: sup_name]})

    listener_pid =
      start_supervised!(
        {Listener,
         port: 0, reply_to_sender: true, handler_supervisor: sup_name, handler_registry: reg_name}
      )

    port = Listener.port(listener_pid)

    {:ok, sup: sup_name, reg: reg_name, port: port, listener: listener_pid}
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp open_client do
    {:ok, socket} = :gen_udp.open(0, [:binary, active: true])
    socket
  end

  defp padded_chaddr(mac), do: mac <> :binary.copy(<<0>>, 16 - byte_size(mac))

  defp send_discover(client, mac, port, xid \\ nil) do
    xid = xid || :rand.uniform(0xFFFFFFFF)

    pkt =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 6,
        hops: 0,
        xid: xid,
        secs: 0,
        flags: 0,
        ciaddr: {0, 0, 0, 0},
        yiaddr: {0, 0, 0, 0},
        siaddr: {0, 0, 0, 0},
        giaddr: {0, 0, 0, 0},
        chaddr: padded_chaddr(mac),
        sname: "",
        file: "",
        options: [{53, 1}, {55, [1, 3, 6, 51]}]
      })

    :gen_udp.send(client, {127, 0, 0, 1}, port, pkt)
    xid
  end

  defp send_request(client, mac, xid, requested_ip, port, extra_options \\ []) do
    pkt =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 6,
        hops: 0,
        xid: xid,
        secs: 0,
        flags: 0,
        ciaddr: {0, 0, 0, 0},
        yiaddr: {0, 0, 0, 0},
        siaddr: {0, 0, 0, 0},
        giaddr: {0, 0, 0, 0},
        chaddr: padded_chaddr(mac),
        sname: "",
        file: "",
        options: [{53, 3}, {50, requested_ip} | extra_options]
      })

    :gen_udp.send(client, {127, 0, 0, 1}, port, pkt)
  end

  defp recv_packet(socket, timeout \\ 500) do
    receive do
      {:udp, ^socket, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        pkt
    after
      timeout -> flunk("no UDP packet received within #{timeout}ms")
    end
  end

  defp refute_packet(socket, timeout \\ 200) do
    receive do
      {:udp, ^socket, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        flunk("expected no UDP packet, got #{inspect(pkt)}")
    after
      timeout -> :ok
    end
  end

  # ── DISCOVER → OFFER ───────────────────────────────────────────────────────

  test "OFFER op and message type", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert offer.op == 2
    assert {53, 2} in offer.options

    :gen_udp.close(client)
  end

  test "OFFER xid echoes the DISCOVER xid", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert offer.xid == xid

    :gen_udp.close(client)
  end

  test "OFFER chaddr echoes the client hardware address", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert binary_part(offer.chaddr, 0, 6) == @mac_a

    :gen_udp.close(client)
  end

  test "OFFER yiaddr is an IP from the pool", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert offer.yiaddr in Pool.ip_range(@pool)

    :gen_udp.close(client)
  end

  test "OFFER carries correct subnet mask", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert {1, @pool.subnet_mask} in offer.options

    :gen_udp.close(client)
  end

  test "OFFER carries correct gateway", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert {3, [@pool.gateway]} in offer.options

    :gen_udp.close(client)
  end

  test "OFFER carries correct lease time", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert {51, @pool.lease_duration_seconds} in offer.options

    :gen_udp.close(client)
  end

  test "OFFER creates a lease in :offered state in the store", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert {:ok, lease} = Store.get_lease_by_ip(offer.yiaddr)
    assert lease.state == :offered
    assert lease.mac == @mac_a

    :gen_udp.close(client)
  end

  # ── DISCOVER → OFFER → REQUEST → ACK ──────────────────────────────────────

  test "ACK op and message type", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    ack = recv_packet(client)

    assert ack.op == 2
    assert {53, 5} in ack.options

    :gen_udp.close(client)
  end

  test "ACK yiaddr matches the offered IP", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    ack = recv_packet(client)

    assert ack.yiaddr == offer.yiaddr

    :gen_udp.close(client)
  end

  test "ACK xid echoes the exchange xid", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    ack = recv_packet(client)

    assert ack.xid == xid

    :gen_udp.close(client)
  end

  test "ACK transitions lease to :bound state in the store", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    _ack = recv_packet(client)

    assert {:ok, lease} = Store.get_lease_by_ip(offer.yiaddr)
    assert lease.state == :bound
    assert lease.mac == @mac_a

    :gen_udp.close(client)
  end

  test "handler terminates after ACK", %{port: port, sup: sup} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    _ack = recv_packet(client)

    assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end)

    :gen_udp.close(client)
  end

  # ── Concurrent exchanges ───────────────────────────────────────────────────

  test "two concurrent clients receive different IPs", %{port: port} do
    client_a = open_client()
    client_b = open_client()

    send_discover(client_a, @mac_a, port)
    send_discover(client_b, @mac_b, port)

    offer_a = recv_packet(client_a)
    offer_b = recv_packet(client_b)

    assert offer_a.yiaddr != offer_b.yiaddr
    assert offer_a.yiaddr in Pool.ip_range(@pool)
    assert offer_b.yiaddr in Pool.ip_range(@pool)

    :gen_udp.close(client_a)
    :gen_udp.close(client_b)
  end

  test "two clients can complete full exchanges concurrently without interference", %{port: port} do
    client_a = open_client()
    client_b = open_client()

    xid_a = send_discover(client_a, @mac_a, port)
    xid_b = send_discover(client_b, @mac_b, port)

    offer_a = recv_packet(client_a)
    offer_b = recv_packet(client_b)

    send_request(client_a, @mac_a, xid_a, offer_a.yiaddr, port)
    send_request(client_b, @mac_b, xid_b, offer_b.yiaddr, port)

    ack_a = recv_packet(client_a)
    ack_b = recv_packet(client_b)

    assert ack_a.yiaddr == offer_a.yiaddr
    assert ack_b.yiaddr == offer_b.yiaddr
    assert ack_a.yiaddr != ack_b.yiaddr

    assert {:ok, lease_a} = Store.get_lease_by_ip(offer_a.yiaddr)
    assert {:ok, lease_b} = Store.get_lease_by_ip(offer_b.yiaddr)
    assert lease_a.state == :bound
    assert lease_b.state == :bound

    :gen_udp.close(client_a)
    :gen_udp.close(client_b)
  end

  test "a second DISCOVER from the same MAC returns the same IP", %{port: port} do
    client = open_client()

    send_discover(client, @mac_a, port)
    offer1 = recv_packet(client)

    send_discover(client, @mac_a, port)
    offer2 = recv_packet(client)

    assert offer1.yiaddr == offer2.yiaddr

    :gen_udp.close(client)
  end

  test "a retransmitted DISCOVER (same xid) gets the same OFFER again", %{port: port, sup: sup} do
    client = open_client()

    xid = send_discover(client, @mac_a, port)
    offer1 = recv_packet(client)

    send_discover(client, @mac_a, port, xid)
    offer2 = recv_packet(client)

    assert offer2.xid == xid
    assert offer2.yiaddr == offer1.yiaddr
    assert DynamicSupervisor.count_children(sup).active == 1

    :gen_udp.close(client)
  end

  test "two clients using the same xid get separate exchanges", %{port: port} do
    client_a = open_client()
    client_b = open_client()

    xid = send_discover(client_a, @mac_a, port)
    offer_a = recv_packet(client_a)

    send_discover(client_b, @mac_b, port, xid)
    offer_b = recv_packet(client_b)

    assert offer_b.xid == xid
    refute offer_b.yiaddr == offer_a.yiaddr

    :gen_udp.close(client_a)
    :gen_udp.close(client_b)
  end

  # ── Lease clock ────────────────────────────────────────────────────────────

  test "a client that DISCOVERs again while its lease is bound is ACKed the same IP", %{
    port: port
  } do
    client = open_client()

    xid1 = send_discover(client, @mac_a, port)
    offer1 = recv_packet(client)
    send_request(client, @mac_a, xid1, offer1.yiaddr, port)
    _ack1 = recv_packet(client)

    xid2 = send_discover(client, @mac_a, port)
    offer2 = recv_packet(client)
    send_request(client, @mac_a, xid2, offer2.yiaddr, port)
    ack2 = recv_packet(client)

    assert offer2.yiaddr == offer1.yiaddr
    assert {53, 5} in ack2.options
    assert ack2.yiaddr == offer1.yiaddr
    assert {:ok, %{state: :bound}} = Store.get_lease_by_ip(offer1.yiaddr)

    :gen_udp.close(client)
  end

  test "the lease runs from the ACK, not from the OFFER", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    {:ok, offered} = Store.get_lease_by_ip(offer.yiaddr)

    # Deliberate: time must pass between OFFER and ACK to tell the lease
    # clocks apart. Stay under the 1 s handler timeout configured for tests.
    Process.sleep(600)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    _ack = recv_packet(client)
    {:ok, bound} = Store.get_lease_by_ip(offer.yiaddr)

    assert DateTime.diff(bound.expires_at, offered.expires_at, :millisecond) >= 500

    :gen_udp.close(client)
  end

  # ── REQUEST edge cases ─────────────────────────────────────────────────────

  test "REQUEST naming another server is not ACKed and withdraws our offer", %{
    port: port,
    sup: sup
  } do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    send_request(client, @mac_a, xid, offer.yiaddr, port, [{54, {10, 9, 9, 9}}])

    refute_packet(client)
    assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end)
    assert {:error, :not_found} = Store.get_lease_by_ip(offer.yiaddr)

    :gen_udp.close(client)
  end

  test "an offer that is never answered is withdrawn when the exchange times out", %{
    port: port,
    sup: sup
  } do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    assert {:ok, %{state: :offered}} = Store.get_lease_by_ip(offer.yiaddr)

    # The test handler timeout is 1 s.
    assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end, 2_000)
    assert {:error, :not_found} = Store.get_lease_by_ip(offer.yiaddr)

    :gen_udp.close(client)
  end

  test "a re-DISCOVER while bound that is never answered keeps the bound lease", %{
    port: port,
    sup: sup
  } do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    send_request(client, @mac_a, xid, offer.yiaddr, port)
    _ack = recv_packet(client)

    send_discover(client, @mac_a, port)
    _offer2 = recv_packet(client)
    assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end, 2_000)

    assert {:ok, %{state: :bound, mac: @mac_a}} = Store.get_lease_by_ip(offer.yiaddr)

    :gen_udp.close(client)
  end

  test "an offer holds its address only for offer_hold_seconds, not a full lease", %{port: port} do
    client = open_client()
    send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    {:ok, offered} = Store.get_lease_by_ip(offer.yiaddr)

    hold = Application.get_env(:shatter, :offer_hold_seconds, 60)
    assert DateTime.diff(offered.expires_at, DateTime.utc_now()) <= hold
    assert hold < @pool.lease_duration_seconds

    :gen_udp.close(client)
  end

  test "REQUEST naming this server is ACKed", %{port: port} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)
    {54, server_id} = List.keyfind(offer.options, 54, 0)

    send_request(client, @mac_a, xid, offer.yiaddr, port, [{54, server_id}])
    ack = recv_packet(client)

    assert {53, 5} in ack.options

    :gen_udp.close(client)
  end

  test "REQUEST for a different IP than offered gets a NAK", %{port: port, sup: sup} do
    client = open_client()
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    send_request(client, @mac_a, xid, {10, 0, 0, 200}, port)
    nak = recv_packet(client)

    assert nak.xid == xid
    assert {53, 6} in nak.options
    assert nak.yiaddr == {0, 0, 0, 0}
    assert eventually(fn -> DynamicSupervisor.count_children(sup).active == 0 end)
    assert {:ok, %{state: :offered}} = Store.get_lease_by_ip(offer.yiaddr)

    :gen_udp.close(client)
  end

  # ── Robustness ─────────────────────────────────────────────────────────────

  test "pool exhaustion logs a warning instead of crashing the handler", %{port: port, sup: sup} do
    :ok = Store.insert_pool(%{@pool | range_end: @pool.range_start})
    client = open_client()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send_discover(client, @mac_a, port)
        _offer = recv_packet(client)

        send_discover(client, @mac_b, port)
        refute_packet(client)
        assert eventually(fn -> DynamicSupervisor.count_children(sup).active <= 1 end)
      end)

    assert log =~ "pool_exhausted"
    refute log =~ "terminating"

    :gen_udp.close(client)
  end

  test "a packet with an out-of-range hlen does not crash the listener", %{
    port: port,
    listener: listener
  } do
    client = open_client()

    bad =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 255,
        hops: 0,
        xid: 1,
        secs: 0,
        flags: 0,
        ciaddr: {0, 0, 0, 0},
        yiaddr: {0, 0, 0, 0},
        siaddr: {0, 0, 0, 0},
        giaddr: {0, 0, 0, 0},
        chaddr: padded_chaddr(@mac_a),
        sname: "",
        file: "",
        options: [{53, 1}]
      })

    :gen_udp.send(client, {127, 0, 0, 1}, port, bad)

    # The listener takes datagrams from one socket in order, so the OFFER
    # shows it has handled the bad packet first. A reply to the bad packet,
    # if any, comes before it.
    xid = send_discover(client, @mac_b, port)
    offer = Stream.repeatedly(fn -> recv_packet(client) end) |> Enum.find(&(&1.xid == xid))
    assert offer.xid == xid
    assert Process.alive?(listener)

    :gen_udp.close(client)
  end

  test "malformed packet is ignored and listener keeps running", %{
    port: port,
    listener: listener
  } do
    client = open_client()
    :gen_udp.send(client, {127, 0, 0, 1}, port, <<0, 1, 2, 3>>)

    # Sent after the malformed packet on the same socket, so handled after it.
    xid = send_discover(client, @mac_a, port)
    offer = recv_packet(client)

    assert offer.xid == xid
    assert Process.alive?(listener)

    :gen_udp.close(client)
  end

  test "a crash in one handler does not affect another in-flight exchange", %{sup: sup, reg: reg} do
    # Start a dedicated listener with a long handler timeout so handler_a is
    # guaranteed to still be alive when we locate and kill it.
    listener_pid =
      start_supervised!(
        {Listener,
         port: 0,
         reply_to_sender: true,
         handler_supervisor: sup,
         handler_registry: reg,
         handler_timeout: 5_000},
        id: :crash_test_listener
      )

    port = Listener.port(listener_pid)

    client_a = open_client()
    client_b = open_client()

    _xid_a = send_discover(client_a, @mac_a, port)
    _offer_a = recv_packet(client_a)

    xid_b = send_discover(client_b, @mac_b, port)
    offer_b = recv_packet(client_b)

    # handler_a registers under its chaddr before it sends the OFFER, so the
    # OFFER means the lookup finds it.
    assert [{handler_a_pid, _}] = Registry.lookup(reg, @mac_a)

    Process.exit(handler_a_pid, :kill)

    send_request(client_b, @mac_b, xid_b, offer_b.yiaddr, port)
    ack_b = recv_packet(client_b)

    assert ack_b.yiaddr == offer_b.yiaddr
    assert {53, 5} in ack_b.options

    :gen_udp.close(client_a)
    :gen_udp.close(client_b)
  end
end
