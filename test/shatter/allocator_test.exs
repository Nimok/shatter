defmodule Shatter.AllocatorTest do
  use ExUnit.Case, async: false

  alias Shatter.{Allocator, Pool, Store}

  @pool %Pool{
    id: :test_pool,
    range_start: {192, 168, 1, 100},
    range_end: {192, 168, 1, 102},
    subnet_mask: {255, 255, 255, 0},
    gateway: {192, 168, 1, 1},
    dns_servers: [{8, 8, 8, 8}],
    lease_duration_seconds: 3600
  }

  @mac <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>

  # The allocator checks inside its transaction that the pool still exists.
  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)
    :ok
  end

  test "first allocation returns ok with a lease" do
    assert {:ok, lease} = Allocator.allocate(@mac, @pool)
    assert lease.mac == @mac
    assert lease.ip in Pool.ip_range(@pool)
    assert lease.state == :offered
  end

  test "same MAC twice returns the same IP" do
    assert {:ok, first} = Allocator.allocate(@mac, @pool)
    assert {:ok, second} = Allocator.allocate(@mac, @pool)
    assert first.ip == second.ip
  end

  test "expired lease IP is reallocated to a new MAC" do
    assert {:ok, original} = Allocator.allocate(@mac, @pool)
    expired = %{original | state: :expired}
    :ok = Store.update_lease(expired)

    new_mac = <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>
    assert {:ok, new_lease} = Allocator.allocate(new_mac, @pool)
    assert new_lease.ip == original.ip
    assert new_lease.mac == new_mac
  end

  test "IP of a lease past its expires_at is reallocated to a new MAC, whatever its state" do
    assert {:ok, original} = Allocator.allocate(@mac, @pool)

    :ok =
      Store.update_lease(%{
        original
        | state: :bound,
          expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      })

    new_mac = <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>
    assert {:ok, new_lease} = Allocator.allocate(new_mac, @pool)
    assert new_lease.ip == original.ip
    assert new_lease.mac == new_mac
  end

  test "a MAC whose lease is past its expires_at gets a fresh lease, not the stale one" do
    assert {:ok, original} = Allocator.allocate(@mac, @pool)

    :ok =
      Store.update_lease(%{
        original
        | state: :bound,
          expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      })

    assert {:ok, lease} = Allocator.allocate(@mac, @pool)
    assert lease.state == :offered
    assert DateTime.compare(lease.expires_at, DateTime.utc_now()) == :gt
  end

  test "an active lease in another pool is not reused for the same MAC" do
    other_pool = %{
      @pool
      | id: :other_pool,
        range_start: {10, 1, 0, 10},
        range_end: {10, 1, 0, 12},
        gateway: {10, 1, 0, 1}
    }

    :ok = Store.insert_pool(other_pool)

    assert {:ok, in_first} = Allocator.allocate(@mac, @pool)
    assert {:ok, in_other} = Allocator.allocate(@mac, other_pool)

    assert in_other.ip in Pool.ip_range(other_pool)
    refute in_other.ip == in_first.ip
  end

  test "pool exhausted returns error when all IPs are taken" do
    pool_ips = Pool.ip_range(@pool)

    pool_ips
    |> Enum.with_index()
    |> Enum.each(fn {_ip, i} ->
      mac = <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, i>>
      assert {:ok, _} = Allocator.allocate(mac, @pool)
    end)

    new_mac = <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>
    assert {:error, :pool_exhausted} = Allocator.allocate(new_mac, @pool)
  end

  # ── bind / renew / release / decline ──────────────────────────────────────

  @other_mac <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>

  defp lease_at(ip, mac, state, expires_in) do
    :ok =
      Store.insert_lease(%Shatter.Lease{
        ip: ip,
        mac: mac,
        state: state,
        expires_at: DateTime.add(DateTime.utc_now(), expires_in, :second)
      })
  end

  test "bind refuses an address held for another MAC and leaves that lease alone" do
    lease_at({192, 168, 1, 100}, @other_mac, :bound, 600)

    assert {:error, :taken} = Allocator.bind(@mac, {192, 168, 1, 100}, @pool)
    assert {:ok, %{mac: @other_mac, state: :bound}} = Store.get_lease_by_ip({192, 168, 1, 100})
  end

  test "bind takes over an address whose other-MAC lease has lapsed" do
    lease_at({192, 168, 1, 100}, @other_mac, :offered, -1)

    assert {:ok, %{mac: @mac, state: :bound}} = Allocator.bind(@mac, {192, 168, 1, 100}, @pool)
  end

  test "bind restarts the clock on the MAC's own lease and records client details" do
    lease_at({192, 168, 1, 100}, @mac, :offered, 5)

    assert {:ok, lease} =
             Allocator.bind(@mac, {192, 168, 1, 100}, @pool, hostname: "h", client_id: "c")

    assert %{state: :bound, hostname: "h", client_id: "c"} = lease
    assert DateTime.diff(lease.expires_at, DateTime.utc_now()) > 3590
  end

  test "renew needs a record of this MAC on the address" do
    assert {:error, :not_found} = Allocator.renew(@mac, {192, 168, 1, 100}, @pool)

    lease_at({192, 168, 1, 100}, @other_mac, :bound, -1)
    assert {:error, :not_found} = Allocator.renew(@mac, {192, 168, 1, 100}, @pool)

    lease_at({192, 168, 1, 100}, @other_mac, :bound, 600)
    assert {:error, :taken} = Allocator.renew(@mac, {192, 168, 1, 100}, @pool)

    lease_at({192, 168, 1, 100}, @mac, :expired, -60)
    assert {:ok, %{mac: @mac, state: :bound}} = Allocator.renew(@mac, {192, 168, 1, 100}, @pool)
  end

  test "release frees only the MAC's own lease" do
    {:ok, lease} = Allocator.allocate(@mac, @pool)

    assert {:error, :not_found} = Allocator.release(@other_mac, lease.ip)
    assert {:ok, %{state: :expired}} = Allocator.release(@mac, lease.ip)

    assert {:ok, %{ip: ip, mac: @other_mac}} =
             Allocator.allocate(@other_mac, @pool, requested_ip: lease.ip)

    assert ip == lease.ip
  end

  test "a declined address is held for no one until the pool's lease duration passes" do
    {:ok, lease} = Allocator.allocate(@mac, @pool)

    assert {:error, :not_found} = Allocator.decline(@other_mac, lease.ip, @pool)
    assert {:ok, %{state: :declined}} = Allocator.decline(@mac, lease.ip, @pool)

    assert {:ok, again} = Allocator.allocate(@mac, @pool)
    refute again.ip == lease.ip
    assert {:ok, other} = Allocator.allocate(@other_mac, @pool, requested_ip: lease.ip)
    refute other.ip == lease.ip
    assert {:error, :taken} = Allocator.bind(@other_mac, lease.ip, @pool)
  end

  test "allocate honours a free requested IP and ignores a held or out-of-pool one" do
    assert {:ok, %{ip: {192, 168, 1, 102}}} =
             Allocator.allocate(@mac, @pool, requested_ip: {192, 168, 1, 102})

    assert {:ok, %{ip: {192, 168, 1, 100}}} =
             Allocator.allocate(@other_mac, @pool, requested_ip: {192, 168, 1, 102})

    third = <<0xAA, 0, 0, 0, 0, 3>>

    assert {:ok, %{ip: {192, 168, 1, 101}}} =
             Allocator.allocate(third, @pool, requested_ip: {10, 0, 0, 1})
  end
end
