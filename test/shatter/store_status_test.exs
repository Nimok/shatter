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
      assert Store.status() == %{mnesia_status: :running, lease_count: 0, pool_count: 0}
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
end
