defmodule Shatter.Network.LeaseLifecycleTest do
  @moduledoc """
  Over UDP loopback: REQUESTs with no exchange waiting (SELECTING after
  timeout, INIT-REBOOT, RENEWING, REBINDING), DECLINE, RELEASE, INFORM,
  DISCOVER with a requested IP, and the race between an expiring OFFER and
  its REQUEST.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Shatter.Network.{HandlerSupervisor, Listener}
  alias Shatter.{DHCP.Packet, Lease, Pool, Store}

  @server_ip {10, 0, 0, 2}
  @other_server {10, 0, 0, 99}

  @pool %Pool{
    id: :lifecycle_pool,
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
  @zero {0, 0, 0, 0}

  @discover 1
  @request 3
  @decline 4
  @ack 5
  @nak 6
  @release 7
  @inform 8

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)
    # Offers start at range_start (next-fit cursor; see Shatter.Allocator).
    :ok = Shatter.Allocator.reset_cursor(@pool.id)

    n = System.unique_integer([:positive])
    sup = :"handler_sup_#{n}"
    reg = :"handler_reg_#{n}"

    start_supervised!({Registry, keys: :unique, name: reg})
    start_supervised!({HandlerSupervisor, [name: sup]})

    listener =
      start_supervised!(
        {Listener,
         port: 0,
         reply_to_sender: true,
         handler_supervisor: sup,
         handler_registry: reg,
         server_ip: @server_ip}
      )

    {:ok, client} = :gen_udp.open(0, [:binary, active: true])
    on_exit(fn -> :gen_udp.close(client) end)

    {:ok, port: Listener.port(listener), client: client, sup: sup}
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp send_msg(ctx, type, mac, opts \\ []) do
    xid = Keyword.get(opts, :xid, :rand.uniform(0xFFFFFFFF))

    pkt =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 6,
        hops: 0,
        xid: xid,
        secs: 0,
        flags: Keyword.get(opts, :flags, 0),
        ciaddr: Keyword.get(opts, :ciaddr, @zero),
        yiaddr: @zero,
        siaddr: @zero,
        giaddr: Keyword.get(opts, :giaddr, @zero),
        chaddr: mac <> :binary.copy(<<0>>, 10),
        sname: "",
        file: "",
        options: [{53, type} | Keyword.get(opts, :options, [])]
      })

    :ok = :gen_udp.send(ctx.client, {127, 0, 0, 1}, ctx.port, pkt)
    xid
  end

  defp recv(%{client: client}, timeout \\ 500) do
    receive do
      {:udp, ^client, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        pkt
    after
      timeout -> flunk("no UDP packet received within #{timeout}ms")
    end
  end

  defp refute_reply(timeout \\ 200) do
    receive do
      {:udp, _socket, _ip, _port, data} ->
        flunk("expected no reply, got #{inspect(Packet.parse(data))}")
    after
      timeout -> :ok
    end
  end

  defp type(pkt), do: pkt.options |> List.keyfind(53, 0) |> elem(1)

  # A full DISCOVER / OFFER / REQUEST / ACK; returns the bound address.
  defp dora(ctx, mac, discover_options \\ []) do
    xid = send_msg(ctx, @discover, mac, options: discover_options)
    offer = recv(ctx)
    send_msg(ctx, @request, mac, xid: xid, options: [{50, offer.yiaddr}, {54, @server_ip}])
    ack = recv(ctx)
    assert type(ack) == @ack
    ack.yiaddr
  end

  defp put_lease(ip, mac, state, expires_in_seconds) do
    :ok =
      Store.insert_lease(%Lease{
        ip: ip,
        mac: mac,
        state: state,
        expires_at: DateTime.add(DateTime.utc_now(), expires_in_seconds, :second)
      })
  end

  defp lease!(ip) do
    {:ok, lease} = Store.get_lease_by_ip(ip)
    lease
  end

  # Messages with no reply: give the listener time to start the handler, then
  # wait for it to finish.
  defp quiesce(sup) do
    Process.sleep(50)

    Enum.reduce_while(1..50, nil, fn _, _ ->
      if DynamicSupervisor.count_children(sup).active == 0,
        do: {:halt, :ok},
        else:
          (
            Process.sleep(10)
            {:cont, nil}
          )
    end)
  end

  defp seconds_left(lease), do: DateTime.diff(lease.expires_at, DateTime.utc_now())

  # ── SELECTING ──────────────────────────────────────────────────────────────

  test "REQUEST for an offer that went to another MAC in the meantime is NAKed and the other lease is kept",
       ctx do
    xid = send_msg(ctx, @discover, @mac_a)
    offer = recv(ctx)
    # The offer expired and the address was given to B before A's REQUEST.
    put_lease(offer.yiaddr, @mac_b, :bound, 3600)

    send_msg(ctx, @request, @mac_a, xid: xid, options: [{50, offer.yiaddr}, {54, @server_ip}])
    nak = recv(ctx)

    assert type(nak) == @nak
    assert nak.xid == xid
    assert %Lease{mac: @mac_b, state: :bound} = lease!(offer.yiaddr)
  end

  test "REQUEST for an offer whose pool was deleted in the meantime is NAKed and nothing is bound",
       ctx do
    xid = send_msg(ctx, @discover, @mac_a)
    offer = recv(ctx)
    :ok = Store.delete_pool(@pool.id)

    send_msg(ctx, @request, @mac_a, xid: xid, options: [{50, offer.yiaddr}, {54, @server_ip}])
    nak = recv(ctx)

    assert type(nak) == @nak
    refute match?({:ok, %Lease{state: :bound}}, Store.get_lease_by_ip(offer.yiaddr))
  end

  test "REQUEST for an offer that expired but was not taken is ACKed", ctx do
    xid = send_msg(ctx, @discover, @mac_a)
    offer = recv(ctx)
    put_lease(offer.yiaddr, @mac_a, :offered, -5)

    send_msg(ctx, @request, @mac_a, xid: xid, options: [{50, offer.yiaddr}, {54, @server_ip}])
    ack = recv(ctx)

    assert type(ack) == @ack
    assert %Lease{mac: @mac_a, state: :bound} = lease = lease!(offer.yiaddr)
    assert seconds_left(lease) > 86_000
  end

  test "SELECTING REQUEST to us after the exchange ended is verified against the store and ACKed",
       ctx do
    send_msg(ctx, @discover, @mac_a)
    offer = recv(ctx)

    # A new xid: no exchange is registered for it.
    send_msg(ctx, @request, @mac_a, options: [{50, offer.yiaddr}, {54, @server_ip}])
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.yiaddr == offer.yiaddr
    assert %Lease{state: :bound} = lease!(offer.yiaddr)
  end

  test "SELECTING REQUEST to another server with no exchange gets no reply", ctx do
    ip = dora(ctx, @mac_a)

    send_msg(ctx, @request, @mac_a, options: [{50, ip}, {54, @other_server}])

    refute_reply()
  end

  # ── INIT-REBOOT ────────────────────────────────────────────────────────────

  test "INIT-REBOOT for the client's own bound lease is ACKed and the lease clock restarts",
       ctx do
    ip = dora(ctx, @mac_a)
    put_lease(ip, @mac_a, :bound, 10)

    xid = send_msg(ctx, @request, @mac_a, options: [{50, ip}])
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.xid == xid
    assert ack.yiaddr == ip
    assert {51, 86_400} in ack.options
    assert seconds_left(lease!(ip)) > 86_000
  end

  test "INIT-REBOOT for the client's own lapsed lease that nobody took is ACKed and rebound",
       ctx do
    put_lease({10, 0, 0, 105}, @mac_a, :expired, -60)

    send_msg(ctx, @request, @mac_a, options: [{50, {10, 0, 0, 105}}])
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.yiaddr == {10, 0, 0, 105}
    assert %Lease{mac: @mac_a, state: :bound} = lease!({10, 0, 0, 105})
  end

  test "INIT-REBOOT for an address held by another MAC is NAKed", ctx do
    ip = dora(ctx, @mac_b)

    xid = send_msg(ctx, @request, @mac_a, options: [{50, ip}])
    nak = recv(ctx)

    assert type(nak) == @nak
    assert nak.xid == xid
    assert nak.yiaddr == @zero
    assert %Lease{mac: @mac_b, state: :bound} = lease!(ip)
  end

  test "INIT-REBOOT for an address outside the client's network is NAKed", ctx do
    send_msg(ctx, @request, @mac_a, options: [{50, {192, 168, 7, 7}}])
    nak = recv(ctx)

    assert type(nak) == @nak
  end

  test "INIT-REBOOT for an address on the right subnet but outside our range gets no reply (split scope)",
       ctx do
    # 10.0.0.200 is on the pool's /24 but outside 10.0.0.100-110: another
    # server on the segment may own it, so a NAK would knock its client off.
    send_msg(ctx, @request, @mac_a, options: [{50, {10, 0, 0, 200}}])

    refute_reply()
  end

  test "INIT-REBOOT with no record of the client gets no reply", ctx do
    send_msg(ctx, @request, @mac_a, options: [{50, {10, 0, 0, 104}}])

    refute_reply()
    assert {:error, :not_found} = Store.get_lease_by_ip({10, 0, 0, 104})
  end

  test "INIT-REBOOT for an address whose lapsed lease was another MAC's gets no reply", ctx do
    put_lease({10, 0, 0, 104}, @mac_b, :bound, -60)

    send_msg(ctx, @request, @mac_a, options: [{50, {10, 0, 0, 104}}])

    refute_reply()
    assert %Lease{mac: @mac_b} = lease!({10, 0, 0, 104})
  end

  # ── RENEWING / REBINDING ───────────────────────────────────────────────────

  test "RENEWING REQUEST is ACKed with ciaddr echoed and expires_at reset", ctx do
    ip = dora(ctx, @mac_a, [{12, "laptop"}])
    put_lease(ip, @mac_a, :bound, 10)
    :ok = Store.update_lease(%{lease!(ip) | hostname: "laptop"})

    xid = send_msg(ctx, @request, @mac_a, ciaddr: ip)
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.xid == xid
    assert ack.yiaddr == ip
    assert ack.ciaddr == ip
    assert {51, 86_400} in ack.options
    lease = lease!(ip)
    assert lease.state == :bound
    assert seconds_left(lease) > 86_000
    assert lease.hostname == "laptop", "a renewal without option 12 keeps the recorded hostname"
  end

  test "REBINDING REQUEST (broadcast, ciaddr set) is ACKed", ctx do
    ip = dora(ctx, @mac_a)
    put_lease(ip, @mac_a, :bound, 10)

    send_msg(ctx, @request, @mac_a, ciaddr: ip, flags: 0x8000)
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.yiaddr == ip
    assert seconds_left(lease!(ip)) > 86_000
  end

  test "RENEWING a lapsed lease that nobody took is ACKed", ctx do
    put_lease({10, 0, 0, 103}, @mac_a, :bound, -60)

    send_msg(ctx, @request, @mac_a, ciaddr: {10, 0, 0, 103})
    ack = recv(ctx)

    assert type(ack) == @ack
    assert %Lease{mac: @mac_a, state: :bound} = lease!({10, 0, 0, 103})
  end

  test "RENEWING an address now held by another MAC is NAKed and the other lease is kept", ctx do
    ip = dora(ctx, @mac_b)

    send_msg(ctx, @request, @mac_a, ciaddr: ip)
    nak = recv(ctx)

    assert type(nak) == @nak
    assert %Lease{mac: @mac_b, state: :bound} = lease!(ip)
  end

  test "RENEWING that also carries options 50 and 54 is treated as RENEWING, not INIT-REBOOT",
       ctx do
    # A relayed client's address is in a non-local pool; its unicast renewal
    # arrives with giaddr 0. INIT-REBOOT handling would pick the local pool by
    # giaddr and NAK.
    relay_pool = %{
      @pool
      | id: :relay_pool,
        range_start: {10, 1, 0, 10},
        range_end: {10, 1, 0, 20},
        gateway: {10, 1, 0, 1},
        local: false
    }

    :ok = Store.insert_pool(relay_pool)
    put_lease({10, 1, 0, 15}, @mac_a, :bound, 600)

    send_msg(ctx, @request, @mac_a,
      ciaddr: {10, 1, 0, 15},
      options: [{50, {10, 1, 0, 15}}, {54, @server_ip}]
    )

    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.yiaddr == {10, 1, 0, 15}
    assert seconds_left(lease!({10, 1, 0, 15})) > 86_000
  end

  test "RENEWING with no record of the client gets no reply", ctx do
    send_msg(ctx, @request, @mac_a, ciaddr: {10, 0, 0, 107})
    refute_reply()

    send_msg(ctx, @request, @mac_a, ciaddr: {172, 16, 0, 1})
    refute_reply()
  end

  test "RENEWING a declined address is NAKed", ctx do
    put_lease({10, 0, 0, 103}, @mac_a, :declined, 600)

    send_msg(ctx, @request, @mac_a, ciaddr: {10, 0, 0, 103})
    nak = recv(ctx)

    assert type(nak) == @nak
  end

  # ── RELEASE ────────────────────────────────────────────────────────────────

  test "RELEASE expires the lease and the address can be requested by another client at once",
       ctx do
    ip = dora(ctx, @mac_a)

    send_msg(ctx, @release, @mac_a, ciaddr: ip, options: [{54, @server_ip}])
    refute_reply()
    assert %Lease{state: :expired} = lease!(ip)

    send_msg(ctx, @discover, @mac_b, options: [{50, ip}])
    offer = recv(ctx)
    assert offer.yiaddr == ip
  end

  test "RELEASE from a MAC that does not hold the lease is ignored", ctx do
    ip = dora(ctx, @mac_a)

    send_msg(ctx, @release, @mac_b, ciaddr: ip, options: [{54, @server_ip}])
    quiesce(ctx.sup)

    refute_reply()
    assert %Lease{mac: @mac_a, state: :bound} = lease!(ip)
  end

  test "RELEASE naming another server is ignored", ctx do
    ip = dora(ctx, @mac_a)

    send_msg(ctx, @release, @mac_a, ciaddr: ip, options: [{54, @other_server}])
    quiesce(ctx.sup)

    assert %Lease{mac: @mac_a, state: :bound} = lease!(ip)
  end

  # ── DECLINE ────────────────────────────────────────────────────────────────

  test "DECLINE withholds the address for a lease duration and it is not offered again", ctx do
    ip = dora(ctx, @mac_a)

    log =
      capture_log(fn ->
        send_msg(ctx, @decline, @mac_a, options: [{50, ip}, {54, @server_ip}])
        refute_reply()
        quiesce(ctx.sup)
      end)

    assert log =~ "aa:bb:cc:dd:ee:01 declined #{:inet.ntoa(ip)}"
    lease = lease!(ip)
    assert lease.state == :declined
    assert seconds_left(lease) > 86_000

    send_msg(ctx, @discover, @mac_b, options: [{50, ip}])
    assert recv(ctx).yiaddr != ip

    send_msg(ctx, @discover, @mac_a)
    assert recv(ctx).yiaddr != ip
  end

  test "DECLINE of an address leased to another MAC is ignored", ctx do
    ip = dora(ctx, @mac_b)

    send_msg(ctx, @decline, @mac_a, options: [{50, ip}, {54, @server_ip}])
    quiesce(ctx.sup)

    assert %Lease{mac: @mac_b, state: :bound} = lease!(ip)
  end

  # ── INFORM ─────────────────────────────────────────────────────────────────

  test "INFORM is ACKed with configuration only: yiaddr 0, no lease time", ctx do
    xid = send_msg(ctx, @inform, @mac_a, ciaddr: {10, 0, 0, 50})
    ack = recv(ctx)

    assert type(ack) == @ack
    assert ack.xid == xid
    assert ack.yiaddr == @zero
    assert ack.ciaddr == {10, 0, 0, 50}
    assert {1, @pool.subnet_mask} in ack.options
    assert {3, [@pool.gateway]} in ack.options
    assert {6, @pool.dns_servers} in ack.options
    assert {54, @server_ip} in ack.options
    assert List.keyfind(ack.options, 51, 0) == nil
    assert {:ok, []} = Store.list_leases()
  end

  # ── DISCOVER with a requested IP (option 50) ───────────────────────────────

  test "DISCOVER requesting a free address in the pool is offered that address", ctx do
    send_msg(ctx, @discover, @mac_a, options: [{50, {10, 0, 0, 108}}])
    assert recv(ctx).yiaddr == {10, 0, 0, 108}
  end

  # RFC 2131 forbids a NAK in reply to DISCOVER (§4.3.1): offer another address.
  test "DISCOVER requesting an address held by another MAC is offered a different one, not NAKed",
       ctx do
    ip = dora(ctx, @mac_b)

    send_msg(ctx, @discover, @mac_a, options: [{50, ip}])
    offer = recv(ctx)

    assert type(offer) == 2
    assert offer.yiaddr != ip
    assert offer.yiaddr in Pool.ip_range(@pool)
  end

  test "DISCOVER requesting another address while the MAC has an active lease is offered its lease",
       ctx do
    ip = dora(ctx, @mac_a)

    send_msg(ctx, @discover, @mac_a, options: [{50, {10, 0, 0, 109}}])
    assert recv(ctx).yiaddr == ip
  end

  test "DISCOVER requesting an address outside the pool is allocated normally", ctx do
    send_msg(ctx, @discover, @mac_a, options: [{50, {192, 168, 7, 7}}])
    assert recv(ctx).yiaddr == @pool.range_start
  end

  # ── Client details ─────────────────────────────────────────────────────────

  test "hostname (12) and client id (61) are recorded on the lease", ctx do
    xid = send_msg(ctx, @discover, @mac_a, options: [{12, "laptop"}, {61, <<1>> <> @mac_a}])
    offer = recv(ctx)
    assert %Lease{hostname: "laptop", client_id: <<1, _::binary>>} = lease!(offer.yiaddr)

    send_msg(ctx, @request, @mac_a,
      xid: xid,
      options: [{50, offer.yiaddr}, {54, @server_ip}, {12, "laptop-2"}]
    )

    assert type(recv(ctx)) == @ack

    assert %Lease{state: :bound, hostname: "laptop-2", client_id: <<1>> <> @mac_a} =
             lease!(offer.yiaddr)
  end
end
