defmodule Shatter.Cluster.ClusterTest do
  @moduledoc """
  Multi-node tests: real Shatter nodes started with `:peer` (see
  `Shatter.Test.Peer`), each with its own Mnesia directory and disc copies.
  A partition is simulated by giving the cut-off nodes a cookie the others do
  not accept and dropping their connections; healing restores the cookie and
  reconnects. `e2e/cluster.sh` covers the same ground over real Docker
  networks. Exclude these tests with `mix test --exclude cluster`.
  """

  use ExUnit.Case, async: false

  alias Shatter.Test.{OnPeer, Peer}

  import Shatter.Test.Peer, only: [call: 4, eventually: 1]

  @moduletag :cluster
  @moduletag timeout: 180_000

  setup do
    prefix = "shatter#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), prefix)
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    %{prefix: prefix, base: base}
  end

  # Starts the peers, connects them, then starts Shatter on all of them at once.
  defp start_cluster(ctx, names) do
    peers = Enum.map(names, &Peer.start(ctx.prefix, &1, ctx.base))
    on_exit(fn -> Enum.each(peers, &Peer.stop/1) end)
    for peer <- peers, do: call(peer, OnPeer, :connect, [Enum.map(peers, & &1.node)])

    peers
    |> Enum.map(&Task.async(fn -> Peer.start_app(&1) end))
    |> Task.await_many(60_000)

    peers
  end

  defp status(peer), do: call(peer, Shatter.Store, :mnesia_status, [])
  defp sorted_nodes(peers), do: peers |> Enum.map(& &1.node) |> Enum.sort()

  test "three nodes started together form one cluster with disc copies and majority on every node",
       ctx do
    [n1, n2, n3] = peers = start_cluster(ctx, [:n1, :n2, :n3])
    all = sorted_nodes(peers)

    for peer <- peers do
      assert call(peer, OnPeer, :table_info, [:disc_copies])
             |> Map.new(fn {t, ns} -> {t, Enum.sort(ns)} end) ==
               %{leases: all, pools: all}

      assert call(peer, OnPeer, :table_info, [:majority]) == %{leases: true, pools: true}
      assert call(peer, :mnesia, :table_info, [:schema, :storage_type]) == :disc_copies
      assert status(peer) == :running
    end

    # A pool written on one node is read on the others, and so is a lease.
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, %{ip: ip}} = call(n2, OnPeer, :allocate, ["mac-a"])
    assert {:ok, %{ip: ^ip, granted_by_node: granted}} = call(n3, OnPeer, :allocate, ["mac-a"])
    assert granted == n2.node
    assert {:ok, [%{id: :cluster_test_pool}]} = call(n3, Shatter.Store, :list_pools, [])
    assert call(n1, OnPeer, :lease_macs, []) == ["mac-a"]
  end

  # Every node answers a broadcast DISCOVER, so the nodes allocate for the
  # same client at once. The allocator's per-MAC lock makes them agree.
  test "concurrent allocations for the same MACs on two nodes give each MAC one address and one lease record",
       ctx do
    [n1, n2, _n3] = start_cluster(ctx, [:n1, :n2, :n3])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    macs = for i <- 1..100, do: "mac-#{i}"
    start_at = System.os_time(:millisecond) + 500

    [on_n1, on_n2] =
      [n1, n2]
      |> Enum.map(fn peer ->
        Task.async(fn -> call(peer, OnPeer, :allocate_together, [macs, start_at]) end)
      end)
      |> Task.await_many(60_000)

    for {{mac, r1}, {mac, r2}} <- Enum.zip(on_n1, on_n2) do
      assert {{:ok, %{ip: ip}}, {:ok, %{ip: ip}}} = {r1, r2}
    end

    assert call(n1, OnPeer, :lease_macs, []) == Enum.sort(macs)
    assert call(n2, OnPeer, :lease_macs, []) == Enum.sort(macs)
  end

  # Every node that answers a broadcast DISCOVER offers the client the same
  # lease record. A node that sees the client's REQUEST name a peer (or whose
  # exchange times out) must not delete that record from under the peer.
  test "a node withdrawing an offer it shares with a peer leaves it for the peer to bind; unbound, it lapses at the offer hold",
       ctx do
    [n1, n2] = start_cluster(ctx, [:n1, :n2])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, %{ip: ip}} = call(n1, OnPeer, :allocate, ["mac-shared"])
    assert {:ok, %{ip: ^ip, state: :offered}} = call(n2, OnPeer, :allocate, ["mac-shared"])

    # The client chose n2: n1 sees its REQUEST first and withdraws its offer.
    assert call(n1, Shatter.Allocator, :withdraw_offer, ["mac-shared", ip]) == :shared

    # Another client asking for that very address does not get it ...
    assert {:ok, %{ip: other_ip}} =
             call(n1, OnPeer, :allocate, ["mac-other", [requested_ip: ip]])

    assert other_ip != ip
    # ... and n2 binds it: an ACK, not a NAK.
    assert {:ok, %{ip: ^ip, state: :bound}} = call(n2, OnPeer, :bind, ["mac-shared", ip])

    # An offer that both nodes withdraw (their exchanges time out) and no node
    # binds still frees its address when the offer hold passes.
    for peer <- [n1, n2],
        do: call(peer, Application, :put_env, [:shatter, :offer_hold_seconds, 1])

    assert {:ok, %{ip: lapsing}} = call(n1, OnPeer, :allocate, ["mac-gone"])
    assert {:ok, %{ip: ^lapsing}} = call(n2, OnPeer, :allocate, ["mac-gone"])

    for peer <- [n1, n2],
        do: :shared = call(peer, Shatter.Allocator, :withdraw_offer, ["mac-gone", lapsing])

    eventually(fn ->
      match?(
        {:ok, %{ip: ^lapsing}},
        call(n2, OnPeer, :allocate, ["mac-next", [requested_ip: lapsing]])
      )
    end)
  end

  test "a node started later joins the existing cluster as a disc replica", ctx do
    [n1, _n2] = start_cluster(ctx, [:n1, :n2])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-early"])

    n3 = Peer.start(ctx.prefix, :n3, ctx.base)
    on_exit(fn -> Peer.stop(n3) end)
    call(n3, OnPeer, :connect, [[n1.node]])
    Peer.start_app(n3)

    assert n3.node in call(n1, :mnesia, :table_info, [:leases, :disc_copies])
    assert n3.node in call(n1, :mnesia, :table_info, [:pools, :disc_copies])
    assert call(n3, OnPeer, :lease_macs, []) == ["mac-early"]
    assert call(n3, OnPeer, :table_info, [:majority]) == %{leases: true, pools: true}
  end

  test "a fresh node can join while a member of the cluster is down", ctx do
    [n1, _n2, n3] = start_cluster(ctx, [:n1, :n2, :n3])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    Peer.stop(n3)
    eventually(fn -> length(call(n1, :mnesia, :system_info, [:running_db_nodes])) == 2 end)

    n4 = Peer.start(ctx.prefix, :n4, ctx.base)
    on_exit(fn -> Peer.stop(n4) end)
    call(n4, OnPeer, :connect, [[n1.node]])
    Peer.start_app(n4)

    assert n4.node in call(n1, :mnesia, :table_info, [:leases, :disc_copies])
    assert call(n4, Shatter.Store, :mnesia_status, []) == :running
    assert {:ok, _} = call(n4, OnPeer, :allocate, ["mac-n4"])
  end

  test "a minority node cannot allocate, and after the partition heals it reloads from the majority and serves again",
       ctx do
    [n1, n2, n3] = start_cluster(ctx, [:n1, :n2, :n3])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    call(n3, OnPeer, :capture_telemetry, [])
    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-existing"])

    # Cut n3 off from n1 and n2.
    call(n3, OnPeer, :partition_from, [[n1.node, n2.node]])
    for peer <- [n1, n2], do: call(peer, OnPeer, :partition_from, [[n3.node]])

    eventually(fn -> status(n3) == :no_majority end)
    assert status(n1) == :running

    # The minority refuses to hand out an address; the majority keeps serving.
    assert call(n3, OnPeer, :allocate, ["mac-minority"]) == {:error, :no_majority}
    # Not even a client that already has a lease, which the minority can read.
    assert "mac-existing" in call(n3, OnPeer, :lease_macs, [])
    assert call(n3, OnPeer, :allocate, ["mac-existing"]) == {:error, :no_majority}
    assert {:ok, %{granted_by_node: granted}} = call(n1, OnPeer, :allocate, ["mac-majority"])
    assert granted == n1.node
    assert %{mnesia_status: :no_majority} = call(n3, Shatter.Store, :status, [])

    # GET /status still answers on the minority, with the counts it can read:
    # its replica still holds mac-existing (granted by n1 before the cut).
    n1_name = Atom.to_string(n1.node)

    assert {200,
            %{
              "mnesia_status" => "no_majority",
              "lease_count" => 1,
              "leases_by_node" => %{^n1_name => 1}
            } = body} =
             call(n3, OnPeer, :get_status, [])

    assert [%{"id" => "cluster_test_pool", "size" => 241, "active" => 1}] = body["pools"]

    events = call(n3, OnPeer, :telemetry_events, [])
    assert {[:shatter, :partition, :quorum_lost], %{}} in events

    assert {[:shatter, :lease, :allocation_failed], %{mac: "mac-minority", reason: :no_majority}} in events

    # Heal: the nodes accept each other again and reconnect. Nothing else.
    for peer <- [n1, n2], do: call(peer, OnPeer, :heal_with, [[n3.node]])
    call(n3, OnPeer, :heal_with, [[n1.node, n2.node]])
    call(n3, OnPeer, :connect, [[n1.node, n2.node]])

    eventually(fn ->
      status(n3) == :running and
        call(n3, OnPeer, :lease_macs, []) == ["mac-existing", "mac-majority"]
    end)

    assert Enum.sort(call(n3, :mnesia, :system_info, [:running_db_nodes])) ==
             sorted_nodes([n1, n2, n3])

    assert Enum.any?(
             call(n3, OnPeer, :telemetry_events, []),
             &match?({[:shatter, :partition, :healed], %{reloaded_from: [_ | _]}}, &1)
           )

    # n3 allocates again, and the majority sees it.
    assert {:ok, %{granted_by_node: granted}} = call(n3, OnPeer, :allocate, ["mac-after-heal"])
    assert granted == n3.node
    assert call(n1, OnPeer, :lease_macs, []) == ["mac-after-heal", "mac-existing", "mac-majority"]
  end

  test "GET /status counts leases per granting node, and answers 200 with nulls once Mnesia stops",
       ctx do
    [n1, n2] = start_cluster(ctx, [:n1, :n2])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-1"])
    assert {:ok, _} = call(n2, OnPeer, :allocate, ["mac-2"])
    assert {:ok, _} = call(n2, OnPeer, :allocate, ["mac-3"])

    for peer <- [n1, n2] do
      assert {200, body} = call(peer, OnPeer, :get_status, [])
      assert body["lease_count"] == 3

      assert body["leases_by_node"] == %{
               Atom.to_string(n1.node) => 1,
               Atom.to_string(n2.node) => 2
             }

      assert [%{"id" => "cluster_test_pool", "active" => 3, "declined" => 0}] = body["pools"]
    end

    :stopped = call(n2, :mnesia, :stop, [])

    assert {200,
            %{
              "mnesia_status" => "stopped",
              "lease_count" => nil,
              "pool_count" => nil,
              "leases_by_node" => nil,
              "pools" => nil
            }} =
             call(n2, OnPeer, :get_status, [])
  end

  test "with two of three nodes down the last one stops allocating", ctx do
    [n1, n2, n3] = start_cluster(ctx, [:n1, :n2, :n3])
    assert call(n1, OnPeer, :insert_pool, []) == :ok

    Peer.stop(n3)

    eventually(fn ->
      status(n1) == :running and length(call(n1, :mnesia, :system_info, [:running_db_nodes])) == 2
    end)

    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-two-of-three"])

    Peer.stop(n2)
    eventually(fn -> status(n1) == :no_majority end)
    assert call(n1, OnPeer, :allocate, ["mac-one-of-three"]) == {:error, :no_majority}
  end

  test "a restarted node rejoins with its disc data and what the cluster wrote while it was down",
       ctx do
    [n1, _n2, n3] = start_cluster(ctx, [:n1, :n2, :n3])
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, _} = call(n3, OnPeer, :allocate, ["mac-before"])

    Peer.stop(n3)
    eventually(fn -> length(call(n1, :mnesia, :system_info, [:running_db_nodes])) == 2 end)
    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-while-down"])

    n3 = Peer.start(ctx.prefix, :n3, ctx.base)
    on_exit(fn -> Peer.stop(n3) end)
    Peer.start_app(n3)

    assert call(n3, OnPeer, :lease_macs, []) == ["mac-before", "mac-while-down"]
    assert status(n3) == :running
    assert n3.node in call(n1, :mnesia, :system_info, [:running_db_nodes])
    assert {:ok, _} = call(n3, OnPeer, :allocate, ["mac-after"])
    assert call(n1, OnPeer, :lease_macs, []) == ["mac-after", "mac-before", "mac-while-down"]
  end
end
