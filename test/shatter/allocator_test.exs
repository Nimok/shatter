defmodule Shatter.AllocatorTest do
  use ExUnit.Case, async: false

  import Shatter.Test.Wait, only: [eventually: 1]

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
    :ok = Allocator.reset_cursor(@pool.id)
    :ok
  end

  # Offers every address in @pool to a fresh MAC; returns the leases in order.
  defp fill_pool do
    for i <- 1..Pool.size(@pool) do
      assert {:ok, lease} = Allocator.allocate(<<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, i>>, @pool)
      lease
    end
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
    [_, original, _] = fill_pool()
    expired = %{original | state: :expired}
    :ok = Store.update_lease(expired)

    new_mac = <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>
    assert {:ok, new_lease} = Allocator.allocate(new_mac, @pool)
    assert new_lease.ip == original.ip
    assert new_lease.mac == new_mac
  end

  test "IP of a lease past its expires_at is reallocated to a new MAC, whatever its state" do
    [original, _, _] = fill_pool()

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

  # ── next-fit search ───────────────────────────────────────────────────────

  test "successive clients get successive addresses; a released one waits for the wrap" do
    assert {:ok, %{ip: {192, 168, 1, 100} = first}} = Allocator.allocate(@mac, @pool)
    assert {:ok, _} = Allocator.release(@mac, first)

    assert {:ok, %{ip: {192, 168, 1, 101}}} = Allocator.allocate(<<1::48>>, @pool)
    assert {:ok, %{ip: {192, 168, 1, 102}}} = Allocator.allocate(<<2::48>>, @pool)
    # Past the end of the range: wraps round to the released address.
    assert {:ok, %{ip: {192, 168, 1, 100}}} = Allocator.allocate(<<3::48>>, @pool)
    assert {:error, :pool_exhausted} = Allocator.allocate(<<4::48>>, @pool)
  end

  test "the search skips held and declined addresses, wrapping past the end of the range" do
    lease_at({192, 168, 1, 100}, @other_mac, :bound, 600)
    lease_at({192, 168, 1, 102}, <<9::48>>, :declined, 600)
    assert {:ok, %{ip: {192, 168, 1, 101}}} = Allocator.allocate(@mac, @pool)

    # The cursor is at .102 (declined), then wraps to .100 (bound) and .101.
    :ok = Allocator.withdraw_offer(@mac, {192, 168, 1, 101})
    assert {:ok, %{ip: {192, 168, 1, 101}}} = Allocator.allocate(<<1::48>>, @pool)
  end

  @big_pool %Pool{
    id: :big_pool,
    range_start: {10, 9, 0, 0},
    range_end: {10, 9, 15, 255},
    subnet_mask: {255, 255, 240, 0},
    gateway: {10, 9, 0, 1},
    dns_servers: [],
    lease_duration_seconds: 3600
  }

  @seed_mac_prefix 0xEE

  # Leases held for 10 minutes on the addresses at `offsets` in @big_pool.
  defp seed_held(offsets) do
    expires_at = DateTime.add(DateTime.utc_now(), 600, :second)

    {:atomic, :ok} =
      :mnesia.transaction(fn ->
        Enum.each(offsets, fn i ->
          record =
            {:leases, Pool.ip_at(@big_pool, i), <<@seed_mac_prefix, i::40>>, expires_at, :bound,
             nil, nil, nil, node()}

          :ok = :mnesia.write(record)
        end)
      end)
  end

  defp setup_big_pool do
    :ok = Store.insert_pool(@big_pool)
    :ok = Allocator.reset_cursor(@big_pool.id)
  end

  # The fallback past the probe limit used to scan the whole table under a
  # table read lock, so it waited for every write in flight anywhere in the
  # table (issue #41). It must not wait for a write to an unrelated address.
  test "the search past a long held run does not wait for another client's uncommitted write" do
    setup_big_pool()
    seed_held(0..99)

    blocker =
      hold_uncommitted(
        {:leases, Pool.ip_at(@big_pool, 2_000), @other_mac,
         DateTime.add(DateTime.utc_now(), 600, :second), :offered, nil, nil, nil, node()}
      )

    task = Task.async(fn -> Allocator.allocate(@mac, @big_pool) end)
    expected = Pool.ip_at(@big_pool, 100)
    assert {:ok, {:ok, %{ip: ^expected}}} = Task.yield(task, 1_000)

    release(blocker)
  end

  # The search past the probe limit picks candidates from a dirty read. Here
  # the first free one is being taken by an uncommitted write the dirty read
  # cannot see. Its locked re-read conflicts with that write, and the search
  # moves on: the transaction waits for the lock or restarts, and a restart
  # starts after the candidate, where the cursor now points.
  test "a candidate taken by an uncommitted write past a long held run is not offered" do
    setup_big_pool()
    seed_held(0..99)
    taken = Pool.ip_at(@big_pool, 100)

    blocker =
      hold_uncommitted(
        {:leases, taken, @other_mac, DateTime.add(DateTime.utc_now(), 600, :second), :offered,
         nil, nil, nil, node()}
      )

    assert :mnesia.dirty_read(:leases, taken) == []
    restarts = :mnesia.system_info(:transaction_restarts)

    task = Task.async(fn -> Allocator.allocate(@mac, @big_pool) end)

    # The search has reached the candidate: it waits for the lock or restarted.
    eventually(fn ->
      :mnesia.system_info(:lock_queue) != [] or
        :mnesia.system_info(:transaction_restarts) > restarts
    end)

    release(blocker)

    expected = Pool.ip_at(@big_pool, 101)
    assert {:ok, %{ip: ^expected}} = Task.await(task)
    assert {:ok, %{mac: @other_mac}} = Store.get_lease_by_ip(taken)
  end

  test "the one free address at the far end of a held block is found; then the pool is full" do
    setup_big_pool()
    last = Pool.size(@big_pool) - 1
    seed_held(0..(last - 1))

    expected = Pool.ip_at(@big_pool, last)
    assert {:ok, %{ip: ^expected}} = Allocator.allocate(@mac, @big_pool)
    assert {:error, :pool_exhausted} = Allocator.allocate(@other_mac, @big_pool)
  end

  test "concurrent allocations behind a long held run each get a distinct address past it" do
    setup_big_pool()
    seed_held(0..2_999)

    ips =
      together(for i <- 1..64, do: fn -> Allocator.allocate(<<0xD1, i::40>>, @big_pool) end)
      |> Enum.map(fn {:ok, lease} -> lease.ip end)

    assert length(Enum.uniq(ips)) == 64
    offsets = Enum.map(ips, &(Shatter.IP.to_int(&1) - Shatter.IP.to_int(@big_pool.range_start)))
    assert Enum.all?(offsets, &(&1 >= 3_000))
  end

  test "a held run longer than the probe limit is skipped" do
    setup_big_pool()
    seed_held(0..2_999)

    assert {:ok, %{ip: ip}} = Allocator.allocate(@mac, @big_pool)
    assert ip == Pool.ip_at(@big_pool, 3_000)
    # The cursor moved past the run: the next client starts from there.
    assert {:ok, %{ip: next}} = Allocator.allocate(@other_mac, @big_pool)
    assert next == Pool.ip_at(@big_pool, 3_001)
  end

  test "in a pool of held leases, the expired, lapsed and deleted ones are found and reused" do
    setup_big_pool()
    seed_held(0..(Pool.size(@big_pool) - 1))
    past = DateTime.add(DateTime.utc_now(), -1, :second)

    expired = %Shatter.Lease{
      ip: Pool.ip_at(@big_pool, 1_000),
      mac: <<1::48>>,
      expires_at: past,
      state: :expired
    }

    lapsed = %Shatter.Lease{
      ip: Pool.ip_at(@big_pool, 2_500),
      mac: <<2::48>>,
      expires_at: past,
      state: :offered
    }

    :ok = Store.update_lease(expired)
    :ok = Store.update_lease(lapsed)

    {:atomic, :ok} =
      :mnesia.transaction(fn -> :mnesia.delete({:leases, Pool.ip_at(@big_pool, 4_000)}) end)

    got =
      for i <- 1..3 do
        assert {:ok, %{ip: ip}} = Allocator.allocate(<<0xF0, i::40>>, @big_pool)
        ip
      end

    assert got == Enum.map([1_000, 2_500, 4_000], &Pool.ip_at(@big_pool, &1))
    assert {:error, :pool_exhausted} = Allocator.allocate(<<0xF1, 0::40>>, @big_pool)
  end

  test "concurrent allocations never offer the same address, nor a held one" do
    setup_big_pool()
    # Short holes between held runs, so concurrent searches walk the same runs.
    held = Enum.reject(0..399, &(rem(&1, 7) == 0))
    seed_held(held)
    held_ips = MapSet.new(held, &Pool.ip_at(@big_pool, &1))

    ips =
      1..200
      |> Task.async_stream(fn i -> Allocator.allocate(<<0xD0, i::40>>, @big_pool) end,
        max_concurrency: 32
      )
      |> Enum.map(fn {:ok, {:ok, lease}} -> lease.ip end)

    assert length(Enum.uniq(ips)) == 200
    refute Enum.any?(ips, &MapSet.member?(held_ips, &1))
  end

  # ── One MAC: the per-MAC lock and the dirty-read-then-verify lookup ────────

  # Like every node of a cluster answering one broadcast DISCOVER, or several
  # exchanges of one client. Each call asks for a different address, so only
  # the existing-lease lookup, under the per-MAC lock, can make them agree.
  test "concurrent allocations for one MAC all offer it the same address, from one lease record" do
    setup_big_pool()

    for round <- 1..10 do
      mac = <<0xBE, 0xEF, round::32>>
      requested = for i <- 0..39, do: Pool.ip_at(@big_pool, round * 100 + i)

      results =
        together(
          for ip <- requested, do: fn -> Allocator.allocate(mac, @big_pool, requested_ip: ip) end
        )

      assert [{:ok, %{ip: ip}}] = Enum.uniq_by(results, fn {:ok, lease} -> lease.ip end)

      assert [{:leases, ^ip, ^mac, _, :offered, _, _, _, _}] =
               :mnesia.dirty_index_read(:leases, mac, :mac)
    end
  end

  # The lookup reads the mac index dirty: a transactional index_read would
  # read-lock the whole table and wait for every allocation in flight.
  test "looking up a client's lease does not wait for another client's uncommitted write" do
    {:ok, %{ip: ip}} = Allocator.allocate(@mac, @pool)

    blocker =
      hold_uncommitted(
        {:leases, {192, 168, 1, 102}, @other_mac, DateTime.add(DateTime.utc_now(), 600, :second),
         :offered, nil, nil, nil, node()}
      )

    task = Task.async(fn -> Allocator.allocate(@mac, @pool) end)
    assert {:ok, {:ok, %{ip: ^ip, mac: @mac}}} = Task.yield(task, 1_000)

    release(blocker)
  end

  # The dirty read only picks candidates; the record re-read under its write
  # lock decides. Here the record moves to another MAC between the two.
  test "a candidate taken over by another MAC before the locked re-read is not offered" do
    {:ok, %{ip: ip}} = Allocator.allocate(@mac, @pool)

    blocker =
      hold_uncommitted(
        {:leases, ip, @other_mac, DateTime.add(DateTime.utc_now(), 600, :second), :bound, nil,
         nil, nil, node()}
      )

    assert [{:leases, ^ip, @mac, _, _, _, _, _, _}] = :mnesia.dirty_read(:leases, ip)

    task = Task.async(fn -> Allocator.allocate(@mac, @pool) end)
    assert Task.yield(task, 200) == nil, "allocate should wait for the record lock"
    release(blocker)

    assert {:ok, %{ip: new_ip, mac: @mac}} = Task.await(task)
    assert new_ip != ip
    assert {:ok, %{mac: @other_mac, state: :bound}} = Store.get_lease_by_ip(ip)
  end

  # ── One MAC on the REQUEST path: bind/renew against a DISCOVER ────────────

  # A client in INIT-REBOOT asks for its old address while a DISCOVER of its
  # has just been offered another one. The REQUEST's binding replaces the offer.
  test "an INIT-REBOOT renew after an offer of another address leaves the MAC one record" do
    lease_at({192, 168, 1, 100}, @mac, :bound, -1)

    assert {:ok, %{ip: {192, 168, 1, 101}, state: :offered}} =
             Allocator.allocate(@mac, @pool, requested_ip: {192, 168, 1, 101})

    assert {:ok, %{ip: {192, 168, 1, 100}, state: :bound}} =
             Allocator.renew(@mac, {192, 168, 1, 100}, @pool)

    assert [{:leases, {192, 168, 1, 100}, @mac, _, :bound, _, _, _, _}] = mac_records(@mac)
  end

  test "binding an address drops the MAC's other active lease in the pool, and only in the pool" do
    other_pool = %{
      @pool
      | id: :other_pool,
        range_start: {10, 1, 0, 10},
        range_end: {10, 1, 0, 12},
        gateway: {10, 1, 0, 1}
    }

    :ok = Store.insert_pool(other_pool)
    lease_at({192, 168, 1, 100}, @mac, :bound, -1)
    lease_at({192, 168, 1, 101}, @mac, :bound, 600)
    lease_at({10, 1, 0, 10}, @mac, :bound, 600)

    assert {:ok, %{state: :bound}} = Allocator.renew(@mac, {192, 168, 1, 100}, @pool)

    assert [{192, 168, 1, 100}, {10, 1, 0, 10}] =
             @mac |> mac_records() |> Enum.map(&elem(&1, 1)) |> Enum.sort(:desc)
  end

  # The same, with the DISCOVER's allocation still in flight when the REQUEST
  # arrives: the per-MAC lock makes the REQUEST wait for it, then see its offer.
  test "renew waits for an allocation for the same MAC in flight, then drops its offer" do
    lease_at({192, 168, 1, 100}, @mac, :bound, -1)

    blocker =
      hold_uncommitted(
        {:leases, {192, 168, 1, 101}, @mac, DateTime.add(DateTime.utc_now(), 60, :second),
         :offered, nil, nil, nil, node()},
        lock_mac: @mac
      )

    task = Task.async(fn -> Allocator.renew(@mac, {192, 168, 1, 100}, @pool) end)
    assert Task.yield(task, 200) == nil, "renew should wait for the per-MAC lock"
    release(blocker)

    assert {:ok, %{ip: {192, 168, 1, 100}, state: :bound}} = Task.await(task)
    assert [{:leases, {192, 168, 1, 100}, @mac, _, :bound, _, _, _, _}] = mac_records(@mac)
  end

  test "concurrent INIT-REBOOT REQUESTs and DISCOVERs for one MAC leave it one record" do
    setup_big_pool()

    for round <- 1..50 do
      mac = <<0xC0, 0xDE, round::32>>
      old_ip = Pool.ip_at(@big_pool, round)

      :ok =
        Store.insert_lease(%Shatter.Lease{
          ip: old_ip,
          mac: mac,
          state: :bound,
          expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
        })

      [offered, renewed] =
        together([
          fn -> Allocator.allocate(mac, @big_pool) end,
          fn -> Allocator.renew(mac, old_ip, @big_pool) end
        ])

      assert {{:ok, _}, {:ok, %{ip: ^old_ip, state: :bound}}} = {offered, renewed}
      assert [{:leases, ^old_ip, ^mac, _, :bound, _, _, _, _}] = mac_records(mac)
    end
  end

  defp mac_records(mac), do: :mnesia.dirty_index_read(:leases, mac, :mac)

  # A transaction that writes `record` and holds it, uncommitted, until
  # `release/1`. With `lock_mac:` it first takes the allocator's per-MAC lock,
  # as `Allocator.allocate/3` does, so it stands for an allocation in flight.
  defp hold_uncommitted(record, opts \\ []) do
    test_pid = self()

    pid =
      spawn_link(fn ->
        {:atomic, :ok} =
          :mnesia.transaction(fn ->
            lock_mac(opts[:lock_mac])
            :ok = :mnesia.write(record)
            send(test_pid, {:written, self()})
            receive do: (:commit -> :ok)
          end)

        send(test_pid, {:committed, self()})
      end)

    assert_receive {:written, ^pid}
    pid
  end

  # The lock Allocator takes on a MAC (its private lock_mac/1).
  defp lock_mac(nil), do: :ok

  defp lock_mac(mac),
    do:
      :mnesia.lock(
        {:global, {Allocator, :mac, mac}, :mnesia.table_info(:leases, :where_to_write)},
        :write
      )

  defp release(pid) do
    send(pid, :commit)
    assert_receive {:committed, ^pid}
  end

  # Runs `funs` in separate processes released at the same moment; their results in order.
  defp together(funs) do
    parent = self()

    pids =
      for {fun, i} <- Enum.with_index(funs) do
        spawn_link(fn ->
          receive do: (:go -> send(parent, {:result, i, fun.()}))
        end)
      end

    Enum.each(pids, &send(&1, :go))

    for i <- 0..(length(pids) - 1) do
      receive do: ({:result, ^i, result} -> result)
    end
  end

  # ── Next-fit cursor lifecycle ──────────────────────────────────────────────

  defp cursor_ref(pool_id), do: :persistent_term.get({Allocator, :cursor, pool_id}, nil)

  test "start_offset/2 spreads node names over the range" do
    size = Pool.size(@big_pool)
    offsets = Enum.map([:n1@host, :n2@host, :n3@host], &Allocator.start_offset(&1, size))

    assert Enum.all?(offsets, &(&1 in 0..(size - 1)))
    assert offsets == Enum.uniq(offsets)
    assert Allocator.start_offset(:n1@host, size) == Allocator.start_offset(:n1@host, size)
    assert Allocator.start_offset(:n1@host, 1) == 0
  end

  test "a new cursor starts at this node's offset, not at range_start" do
    :ok = Store.insert_pool(@big_pool)
    :ok = Allocator.forget_pool(@big_pool.id)

    assert {:ok, %{ip: ip}} = Allocator.allocate(@mac, @big_pool)
    assert ip == Pool.ip_at(@big_pool, Allocator.start_offset(node(), Pool.size(@big_pool)))
  end

  test "reset_cursor/1 starts the search at range_start, even before the cursor exists" do
    :ok = Store.insert_pool(@big_pool)
    :ok = Allocator.forget_pool(@big_pool.id)
    :ok = Allocator.reset_cursor(@big_pool.id)

    assert {:ok, %{ip: {10, 9, 0, 0}}} = Allocator.allocate(@mac, @big_pool)
  end

  test "deleting a pool erases its cursor; a re-created pool gets a fresh one" do
    setup_big_pool()
    assert {:ok, _} = Allocator.allocate(@mac, @big_pool)
    old = cursor_ref(@big_pool.id)
    assert old

    assert :ok = Store.delete_pool(@big_pool.id)
    assert cursor_ref(@big_pool.id) == nil

    :ok = Store.insert_pool(@big_pool)
    assert {:ok, %{ip: ip}} = Allocator.allocate(@other_mac, @big_pool)
    assert ip == Pool.ip_at(@big_pool, Allocator.start_offset(node(), Pool.size(@big_pool)))
    assert cursor_ref(@big_pool.id) not in [nil, old]
  end

  test "forget_pool/1 on a pool with no cursor is a no-op" do
    assert :ok = Allocator.forget_pool(:never_allocated)
    assert cursor_ref(:never_allocated) == nil
  end
end
