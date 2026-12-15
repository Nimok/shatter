defmodule Shatter.LeaseReaperTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Shatter.{Allocator, Lease, LeaseReaper, Pool, Store}

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok
  end

  @mac <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>
  @other_mac <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>

  @one_ip_pool %Pool{
    id: :reaper_pool,
    range_start: {192, 168, 50, 10},
    range_end: {192, 168, 50, 10},
    subnet_mask: {255, 255, 255, 0},
    gateway: {192, 168, 50, 1},
    dns_servers: [{8, 8, 8, 8}],
    lease_duration_seconds: 3600
  }

  defp lease(ip, offset_seconds, state \\ :bound, mac \\ @mac) do
    %Lease{
      ip: ip,
      mac: mac,
      expires_at: DateTime.add(DateTime.utc_now(), offset_seconds, :second),
      state: state
    }
  end

  # A test-owned reaper whose timer never fires on its own during the test.
  defp start_reaper(opts \\ []) do
    start_supervised!({LeaseReaper, Keyword.put_new(opts, :interval_ms, :timer.hours(1))},
      id: make_ref()
    )
  end

  test "a lease with a 1-second TTL is gone after a sweep" do
    reaper = start_reaper()
    ip = {192, 168, 50, 20}
    :ok = Store.insert_lease(lease(ip, 1))

    assert {:ok, []} = LeaseReaper.sweep(reaper)
    assert {:ok, %Lease{ip: ^ip}} = Store.get_lease_by_ip(ip)

    Process.sleep(1_100)

    assert {:ok, [%Lease{ip: ^ip}]} = LeaseReaper.sweep(reaper)
    assert {:error, :not_found} = Store.get_lease_by_ip(ip)
  end

  test "the periodic timer sweeps on its own" do
    ip = {192, 168, 50, 21}
    :ok = Store.insert_lease(lease(ip, 1))
    start_reaper(interval_ms: 50)

    assert eventually(fn -> Store.get_lease_by_ip(ip) == {:error, :not_found} end, 3_000)
  end

  test "a lease in state :expired is deleted even though expires_at is in the future" do
    reaper = start_reaper()
    ip = {192, 168, 50, 22}
    :ok = Store.insert_lease(lease(ip, 3600, :expired))

    assert {:ok, [%Lease{ip: ^ip, state: :expired}]} = LeaseReaper.sweep(reaper)
    assert {:error, :not_found} = Store.get_lease_by_ip(ip)
  end

  test "active leases are not deleted" do
    reaper = start_reaper()
    offered = lease({192, 168, 50, 23}, 3600, :offered)
    bound = lease({192, 168, 50, 24}, 3600, :bound, @other_mac)
    :ok = Store.insert_lease(offered)
    :ok = Store.insert_lease(bound)

    assert {:ok, []} = LeaseReaper.sweep(reaper)
    assert {:ok, ^offered} = Store.get_lease_by_ip(offered.ip)
    assert {:ok, ^bound} = Store.get_lease_by_ip(bound.ip)
  end

  test "an IP freed by the reaper is immediately reallocatable to a new MAC" do
    reaper = start_reaper()
    :ok = Store.insert_pool(@one_ip_pool)
    assert {:ok, original} = Allocator.allocate(@mac, @one_ip_pool)

    :ok =
      Store.update_lease(%{original | expires_at: DateTime.add(DateTime.utc_now(), -1, :second)})

    assert {:ok, [%Lease{mac: @mac}]} = LeaseReaper.sweep(reaper)
    assert {:error, :not_found} = Store.get_lease_by_ip(original.ip)

    assert {:ok, new_lease} = Allocator.allocate(@other_mac, @one_ip_pool)
    assert new_lease.ip == original.ip
    assert new_lease.mac == @other_mac
    assert {:ok, ^new_lease} = Store.get_lease_by_ip(original.ip)
  end

  test "concurrent sweeps don't raise and each expired lease is deleted exactly once" do
    reapers = [start_reaper(), start_reaper()]

    expired_ips = for i <- 1..50, do: {10, 9, 0, i}
    Enum.each(expired_ips, &(:ok = Store.insert_lease(lease(&1, -10))))
    active = lease({10, 9, 1, 1}, 3600)
    :ok = Store.insert_lease(active)

    results =
      for reaper <- reapers, _ <- 1..3 do
        Task.async(fn -> LeaseReaper.sweep(reaper) end)
      end
      |> Task.await_many()

    deleted = Enum.flat_map(results, fn {:ok, leases} -> leases end)
    assert Enum.sort(Enum.map(deleted, & &1.ip)) == Enum.sort(expired_ips)
    assert {:ok, [^active]} = Store.list_leases()
    assert Enum.all?(reapers, &Process.alive?/1)
  end

  test "an aborted sweep is logged as a warning and the reaper keeps running" do
    parent = self()

    delete_fun = fn _now ->
      send(parent, :swept)
      {:error, :no_majority, []}
    end

    reaper = start_reaper(interval_ms: 20, delete_fun: delete_fun)

    log =
      capture_log(fn ->
        assert_receive :swept, 1_000
        assert_receive :swept, 1_000
        assert {:error, :no_majority} = LeaseReaper.sweep(reaper)
      end)

    assert log =~ "LeaseReaper: sweep aborted"
    assert log =~ "no_majority"
    assert Process.alive?(reaper)
  end

  test "the application's reaper is alive under LeaseSupervisor" do
    children = Supervisor.which_children(Shatter.LeaseSupervisor)

    assert [{LeaseReaper, pid, :worker, [LeaseReaper]}] =
             Enum.filter(children, &match?({LeaseReaper, _, _, _}, &1))

    assert pid == Process.whereis(LeaseReaper)
    assert Process.alive?(pid)
  end

  defp eventually(fun, timeout) do
    cond do
      fun.() -> true
      timeout <= 0 -> false
      true -> Process.sleep(25) && eventually(fun, timeout - 25)
    end
  end
end
