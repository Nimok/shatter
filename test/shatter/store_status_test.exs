defmodule Shatter.StoreStatusTest do
  use ExUnit.Case, async: false

  alias Shatter.{Lease, Pool, Store}

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok
  end

  defp info(majority, all_nodes, active_replicas),
    do: %{majority: majority, all_nodes: all_nodes, active_replicas: active_replicas}

  describe "mnesia_status/2" do
    test "is :stopped whenever Mnesia is not running, whatever the tables say" do
      for running <- [:no, :starting, :stopping] do
        assert Store.mnesia_status(running, []) == :stopped
        assert Store.mnesia_status(running, [info(false, [:a], [:a])]) == :stopped
      end
    end

    test "is :running on a single node without majority" do
      assert Store.mnesia_status(:yes, [info(false, [:a], [:a]), info(false, [:a], [:a])]) ==
               :running
    end

    test "is :running when there are no table infos" do
      assert Store.mnesia_status(:yes, []) == :running
    end

    test "ignores unreachable replicas of tables without majority" do
      assert Store.mnesia_status(:yes, [info(false, [:a, :b, :c], [:a])]) == :running
    end

    test "is :running when a strict majority of replicas is active" do
      assert Store.mnesia_status(:yes, [info(true, [:a, :b, :c], [:a, :b])]) == :running
      assert Store.mnesia_status(:yes, [info(true, [:a, :b, :c], [:a, :b, :c])]) == :running
      assert Store.mnesia_status(:yes, [info(true, [:a], [:a])]) == :running
    end

    test "is :no_majority when only a minority of replicas is active" do
      assert Store.mnesia_status(:yes, [info(true, [:a, :b, :c], [:a])]) == :no_majority
    end

    test "is :no_majority when exactly half the replicas are active (majority is strict)" do
      assert Store.mnesia_status(:yes, [info(true, [:a, :b], [:a])]) == :no_majority
      assert Store.mnesia_status(:yes, [info(true, [:a, :b, :c, :d], [:a, :b])]) == :no_majority
    end

    test "is :no_majority if any one majority table has lost it" do
      infos = [info(true, [:a, :b, :c], [:a, :b, :c]), info(true, [:a, :b, :c], [:c])]
      assert Store.mnesia_status(:yes, infos) == :no_majority
    end

    test "only counts active replicas that are among the table's nodes" do
      assert Store.mnesia_status(:yes, [info(true, [:a, :b, :c], [:a, :x, :y])]) == :no_majority
    end
  end

  describe "status on the single-node test setup" do
    test "reports running with zero counts on empty tables" do
      assert Store.status() == %{
               mnesia_status: :running,
               lease_count: 0,
               pool_count: 0,
               leases_by_node: %{},
               pools: []
             }
    end

    test "mnesia_status/0 is :running" do
      assert Store.mnesia_status() == :running
    end

    test "counts only leases active at the given time" do
      now = ~U[2026-06-01 12:00:00Z]
      before = DateTime.add(now, -1, :second)
      later = DateTime.add(now, 60, :second)

      for {n, state, expires_at} <- [
            {1, :offered, later},
            {2, :bound, later},
            {3, :expired, later},
            {4, :bound, before},
            {5, :bound, now}
          ] do
        :ok =
          Store.insert_lease(%Lease{
            ip: {10, 0, 0, n},
            mac: <<n::48>>,
            state: state,
            expires_at: expires_at
          })
      end

      assert Store.count_active_leases(now) == {:ok, 2}
      assert %{lease_count: 2} = Store.status(now)
    end

    test "counts pools" do
      pool = %Pool{
        id: "p1",
        range_start: {10, 0, 0, 100},
        range_end: {10, 0, 0, 110},
        subnet_mask: {255, 255, 255, 0},
        gateway: {10, 0, 0, 1},
        dns_servers: [{1, 1, 1, 1}],
        lease_duration_seconds: 3600,
        local: true
      }

      :ok = Store.insert_pool(pool)
      :ok = Store.insert_pool(%{pool | id: "p2"})

      assert Store.count_pools() == {:ok, 2}
      assert %{pool_count: 2} = Store.status()
    end
  end

  describe "status: leases_by_node and pools" do
    @now ~U[2026-06-01 12:00:00Z]

    defp pool(id, range_start, range_end) do
      %Pool{
        id: id,
        range_start: range_start,
        range_end: range_end,
        subnet_mask: {255, 255, 0, 0},
        gateway: {10, 0, 0, 1},
        dns_servers: [{1, 1, 1, 1}],
        lease_duration_seconds: 3600,
        local: false
      }
    end

    defp lease(ip, state, expires_in, node) do
      %Lease{
        ip: ip,
        mac: <<elem(ip, 2), elem(ip, 3)>>,
        state: state,
        expires_at: DateTime.add(@now, expires_in, :second),
        granted_by_node: node
      }
    end

    test "counts active leases per granting node and active and declined addresses per pool" do
      :ok = Store.insert_pool(pool("a", {10, 0, 0, 100}, {10, 0, 0, 109}))
      :ok = Store.insert_pool(pool("b", {10, 0, 1, 1}, {10, 0, 1, 4}))

      for l <- [
            lease({10, 0, 0, 100}, :bound, 60, :n1@host),
            lease({10, 0, 0, 101}, :offered, 60, :n2@host),
            # Declined and still held: counts toward utilization, not as active.
            lease({10, 0, 0, 102}, :declined, 60, :n1@host),
            # Declined but past expires_at: released, counts nowhere.
            lease({10, 0, 0, 103}, :declined, -1, :n1@host),
            # Expired by time and by state: count nowhere.
            lease({10, 0, 0, 104}, :bound, -1, :n1@host),
            lease({10, 0, 0, 105}, :expired, 60, :n2@host),
            lease({10, 0, 1, 1}, :bound, 60, :n2@host),
            lease({10, 0, 1, 2}, :bound, 60, :n2@host),
            # Active but in no pool: counted per node, not per pool.
            lease({10, 9, 9, 9}, :bound, 60, :n1@host)
          ] do
        :ok = Store.insert_lease(l)
      end

      status = Store.status(@now)

      assert status.lease_count == 5
      assert status.leases_by_node == %{n1@host: 2, n2@host: 3}

      assert status.pools == [
               %{id: "a", size: 10, active: 2, declined: 1, utilization: 0.3},
               %{id: "b", size: 4, active: 2, declined: 0, utilization: 0.5}
             ]
    end

    test "the per-node counts add up to lease_count" do
      for n <- 1..20 do
        node = Enum.at([:n1@host, :n2@host, :n3@host, nil], rem(n, 4))
        state = Enum.at([:offered, :bound, :bound, :expired, :declined], rem(n, 5))

        :ok =
          Store.insert_lease(
            lease({10, 0, 2, n}, state, if(rem(n, 3) == 0, do: -5, else: 60), node)
          )
      end

      status = Store.status(@now)
      assert status.lease_count > 0
      assert status.leases_by_node |> Map.values() |> Enum.sum() == status.lease_count
      assert {:ok, status.lease_count} == Store.count_active_leases(@now)
    end

    test "a size-1 pool with one active lease is fully used; an empty pool is unused" do
      :ok = Store.insert_pool(pool("full", {10, 0, 3, 1}, {10, 0, 3, 1}))
      :ok = Store.insert_pool(pool("empty", {10, 0, 4, 1}, {10, 0, 4, 50}))
      :ok = Store.insert_lease(lease({10, 0, 3, 1}, :bound, 60, :n1@host))

      assert Store.status(@now).pools == [
               %{id: "empty", size: 50, active: 0, declined: 0, utilization: 0.0},
               %{id: "full", size: 1, active: 1, declined: 0, utilization: 1.0}
             ]
    end

    test "does not wait for a write lock on the leases table" do
      :ok = Store.insert_lease(lease({10, 0, 6, 1}, :bound, 60, :n1@host))
      test = self()

      holder =
        spawn(fn ->
          :mnesia.transaction(fn ->
            :mnesia.lock({:table, :leases}, :write)
            send(test, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked
      task = Task.async(fn -> Store.status(@now) end)
      assert {:ok, %{lease_count: 1, leases_by_node: %{n1@host: 1}}} = Task.yield(task, 1_000)
      send(holder, :release)
    end

    test "utilization is rounded to 4 decimals" do
      :ok = Store.insert_pool(pool("thirds", {10, 0, 5, 1}, {10, 0, 5, 3}))
      :ok = Store.insert_lease(lease({10, 0, 5, 1}, :bound, 60, :n1@host))

      assert [%{utilization: 0.3333}] = Store.status(@now).pools
    end
  end
end
