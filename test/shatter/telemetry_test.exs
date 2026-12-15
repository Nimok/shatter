defmodule Shatter.TelemetryTest do
  @moduledoc """
  The `:telemetry` events of `Shatter.Telemetry` and the structured Logger
  metadata of DHCP exchanges. Handlers are global, so every assertion pins the
  MAC (or node) this test used: events from other processes never match.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Shatter.Test.Wait, only: [await_exit: 1]

  alias Shatter.Cluster.NodeMonitor
  alias Shatter.Network.{HandlerSupervisor, Listener}
  alias Shatter.{Allocator, DHCP.Packet, Lease, LeaseReaper, Pool, Store}

  @mac <<0x7E, 0x1E, 0x00, 0x00, 0x00, 0x01>>
  @other_mac <<0x7E, 0x1E, 0x00, 0x00, 0x00, 0x02>>
  @count %{count: 1}

  @pool %Pool{
    id: :telemetry_pool,
    range_start: {10, 0, 0, 100},
    range_end: {10, 0, 0, 100},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 0, 0, 1},
    dns_servers: [{1, 1, 1, 1}],
    lease_duration_seconds: 3600,
    local: true
  }

  @ip {10, 0, 0, 100}

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)

    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler_id,
        Shatter.Telemetry.events(),
        fn event, measurements, metadata, _ ->
          send(test_pid, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  # ── Allocator ──────────────────────────────────────────────────────────────

  test "allocate emits :offered; bind and renew emit :granted with ip, mac and node" do
    node = node()

    assert {:ok, %Lease{ip: @ip, state: :offered}} = Allocator.allocate(@mac, @pool)

    assert_receive {:telemetry, [:shatter, :lease, :offered], @count,
                    %{ip: @ip, mac: @mac, node: ^node} = meta}

    assert map_size(meta) == 3
    refute_received {:telemetry, [:shatter, :lease, :granted], _, %{mac: @mac}}

    assert {:ok, %Lease{ip: @ip, state: :bound}} = Allocator.bind(@mac, @ip, @pool)

    assert_receive {:telemetry, [:shatter, :lease, :granted], @count,
                    %{ip: @ip, mac: @mac, node: ^node} = meta}

    assert map_size(meta) == 3

    assert {:ok, %Lease{ip: @ip, state: :bound}} = Allocator.renew(@mac, @ip, @pool)

    assert_receive {:telemetry, [:shatter, :lease, :granted], @count,
                    %{ip: @ip, mac: @mac, node: ^node}}
  end

  test "an exhausted pool emits :allocation_failed with the MAC and reason" do
    assert {:ok, _} = Allocator.allocate(@mac, @pool)

    assert {:error, :pool_exhausted} = Allocator.allocate(@other_mac, @pool)
    assert_receive {:telemetry, [:shatter, :lease, :allocation_failed], @count, meta}
    assert meta == %{mac: @other_mac, reason: :pool_exhausted}
    refute_received {:telemetry, [:shatter, :lease, :offered], _, %{mac: @other_mac}}
  end

  test "bind of an address held for another MAC emits :allocation_failed with :taken" do
    assert {:ok, _} = Allocator.allocate(@mac, @pool)

    assert {:error, :taken} = Allocator.bind(@other_mac, @ip, @pool)

    assert_receive {:telemetry, [:shatter, :lease, :allocation_failed], @count,
                    %{mac: @other_mac, reason: :taken}}

    refute_received {:telemetry, [:shatter, :lease, :granted], _, %{mac: @other_mac}}
  end

  test "release emits :released and decline emits :declined" do
    assert {:ok, _} = Allocator.bind(@mac, @ip, @pool)
    assert {:ok, %Lease{state: :expired}} = Allocator.release(@mac, @ip)
    assert_receive {:telemetry, [:shatter, :lease, :released], @count, meta}
    assert meta == %{ip: @ip, mac: @mac}

    assert {:ok, _} = Allocator.bind(@other_mac, @ip, @pool)
    assert {:ok, %Lease{state: :declined}} = Allocator.decline(@other_mac, @ip, @pool)
    assert_receive {:telemetry, [:shatter, :lease, :declined], @count, meta}
    assert meta == %{ip: @ip, mac: @other_mac}
  end

  # ── Reaper ─────────────────────────────────────────────────────────────────

  test "the reaper emits :expired for each lease it deletes" do
    expired_ip = {10, 0, 0, 200}
    released_ip = {10, 0, 0, 201}
    live_ip = {10, 0, 0, 202}
    past = DateTime.add(DateTime.utc_now(), -10, :second)
    future = DateTime.add(DateTime.utc_now(), 3600, :second)
    :ok = Store.insert_lease(%Lease{ip: expired_ip, mac: @mac, expires_at: past, state: :bound})

    :ok =
      Store.insert_lease(%Lease{
        ip: released_ip,
        mac: @other_mac,
        expires_at: future,
        state: :expired
      })

    :ok = Store.insert_lease(%Lease{ip: live_ip, mac: @mac, expires_at: future, state: :bound})

    reaper = start_supervised!({LeaseReaper, interval_ms: :timer.hours(1)}, id: make_ref())
    assert {:ok, deleted} = LeaseReaper.sweep(reaper)
    assert Enum.sort(Enum.map(deleted, & &1.ip)) == [expired_ip, released_ip]

    assert_receive {:telemetry, [:shatter, :lease, :expired], @count, meta}
    assert_receive {:telemetry, [:shatter, :lease, :expired], @count, other_meta}

    assert Enum.sort([meta, other_meta]) ==
             Enum.sort([%{ip: expired_ip, mac: @mac}, %{ip: released_ip, mac: @other_mac}])

    refute_received {:telemetry, [:shatter, :lease, :expired], _, %{ip: ^live_ip}}
  end

  test "a sweep that aborts partway emits :expired for the leases it did delete" do
    deleted = %Lease{
      ip: {10, 0, 0, 210},
      mac: @mac,
      expires_at: DateTime.utc_now(),
      state: :bound
    }

    delete_fun = fn _now -> {:error, :no_majority, [deleted]} end

    reaper =
      start_supervised!({LeaseReaper, interval_ms: :timer.hours(1), delete_fun: delete_fun},
        id: make_ref()
      )

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :no_majority} = LeaseReaper.sweep(reaper)
    end)

    assert_receive {:telemetry, [:shatter, :lease, :expired], @count,
                    %{ip: {10, 0, 0, 210}, mac: @mac}}
  end

  # ── Cluster ────────────────────────────────────────────────────────────────

  test "the node monitor emits :node_up and :node_down and logs them" do
    monitor = Process.whereis(NodeMonitor)
    peer = :"telemetry-peer-#{System.unique_integer([:positive])}@127.0.0.1"

    log =
      capture_log([metadata: [:peer]], fn ->
        send(monitor, {:nodeup, peer})
        assert_receive {:telemetry, [:shatter, :cluster, :node_up], @count, %{node: ^peer} = meta}
        assert meta == %{node: peer}

        send(monitor, {:nodedown, peer})

        assert_receive {:telemetry, [:shatter, :cluster, :node_down], @count,
                        %{node: ^peer} = meta}

        assert meta == %{node: peer}
      end)

    assert log =~ ~r/peer=#{peer} \[info\] Cluster: node joined/
    assert log =~ ~r/peer=#{peer} \[warning\] Cluster: node left/
  end

  # ── Quorum ─────────────────────────────────────────────────────────────────

  test "a transaction aborted with no_majority returns :no_majority, emits :quorum_lost and logs a warning" do
    log =
      capture_log(fn ->
        assert {:error, :no_majority} =
                 Store.transaction(fn -> :mnesia.abort({:no_majority, :leases}) end)
      end)

    assert_receive {:telemetry, [:shatter, :partition, :quorum_lost], @count, meta}
    assert meta == %{}
    assert log =~ "[warning] Mnesia: quorum lost, no majority for table :leases"
  end

  test "any other abort does not emit :quorum_lost" do
    assert {:error, :boom} = Store.transaction(fn -> :mnesia.abort(:boom) end)
    refute_received {:telemetry, [:shatter, :partition, :quorum_lost], _, _}
  end

  # ── Over UDP ───────────────────────────────────────────────────────────────

  describe "a DHCP exchange over UDP" do
    setup do
      :ok = Store.insert_pool(@pool)
      n = System.unique_integer([:positive])
      sup = :"telemetry_handler_sup_#{n}"
      reg = :"telemetry_handler_reg_#{n}"
      start_supervised!({Registry, keys: :unique, name: reg})
      start_supervised!({HandlerSupervisor, [name: sup]})

      listener =
        start_supervised!(
          {Listener,
           port: 0, reply_to_sender: true, handler_supervisor: sup, handler_registry: reg}
        )

      {:ok, client} = :gen_udp.open(0, [:binary, active: true])
      on_exit(fn -> :gen_udp.close(client) end)

      {:ok, port: Listener.port(listener), client: client, reg: reg}
    end

    test "DISCOVER/REQUEST emits :offered then :granted, and :allocation_failed for a second MAC",
         ctx do
      node = node()

      xid = send_msg(ctx, 1, @mac)
      assert %{yiaddr: @ip} = recv(ctx)

      assert_receive {:telemetry, [:shatter, :lease, :offered], @count,
                      %{ip: @ip, mac: @mac, node: ^node}}

      send_msg(ctx, 3, @mac, xid, [{50, @ip}])
      assert %{yiaddr: @ip, options: options} = recv(ctx)
      assert {53, 5} = List.keyfind(options, 53, 0)
      assert_receive {:telemetry, [:shatter, :lease, :granted], @count, meta}
      assert meta == %{ip: @ip, mac: @mac, node: node}

      send_msg(ctx, 1, @other_mac)
      assert_receive {:telemetry, [:shatter, :lease, :allocation_failed], @count, meta}, 1_000
      assert meta == %{mac: @other_mac, reason: :pool_exhausted}
    end

    test "log lines of the exchange carry mac, ip and node metadata", ctx do
      log =
        capture_log([format: "$metadata[$level] $message\n", metadata: [:node, :mac, :ip]], fn ->
          xid = send_msg(ctx, 1, @mac)
          assert %{yiaddr: @ip} = recv(ctx)
          assert [{handler, ^xid}] = Registry.lookup(ctx.reg, @mac)
          send_msg(ctx, 3, @mac, xid, [{50, @ip}])
          assert %{yiaddr: @ip} = recv(ctx)
          assert_receive {:telemetry, [:shatter, :lease, :granted], _, %{mac: @mac}}
          # The handler logs right after sending the ACK, then exits.
          await_exit(handler)
        end)

      lines = String.split(log, "\n")
      expected = "node=#{node()} mac=7e:1e:00:00:00:01 ip=10.0.0.100"
      assert "#{expected} [info] DHCP: OFFER sent" in lines
      assert "#{expected} [info] DHCP: ACK sent" in lines
    end
  end

  defp send_msg(ctx, type, mac, xid \\ :rand.uniform(0xFFFFFFFF), options \\ []) do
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
        chaddr: mac <> :binary.copy(<<0>>, 10),
        sname: "",
        file: "",
        options: [{53, type} | options]
      })

    :ok = :gen_udp.send(ctx.client, {127, 0, 0, 1}, ctx.port, pkt)
    xid
  end

  defp recv(%{client: client}) do
    receive do
      {:udp, ^client, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        pkt
    after
      1_000 -> flunk("no UDP packet received within 1000 ms")
    end
  end
end
