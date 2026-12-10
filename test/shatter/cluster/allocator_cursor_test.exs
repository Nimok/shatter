defmodule Shatter.Cluster.AllocatorCursorTest do
  @moduledoc """
  The per-node next-fit cursor (see `Shatter.Allocator`) across a cluster:
  deleting a pool on one node erases its cursor on every node.
  """

  use ExUnit.Case, async: false

  alias Shatter.Test.{OnPeer, Peer}

  import Shatter.Test.Peer, only: [call: 4, eventually: 1]

  @moduletag :cluster
  @moduletag timeout: 180_000

  @key {Shatter.Allocator, :cursor, :cluster_test_pool}

  setup do
    prefix = "shatter#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), prefix)
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    peers = Enum.map([:n1, :n2], &Peer.start(prefix, &1, base))
    on_exit(fn -> Enum.each(peers, &Peer.stop/1) end)
    for peer <- peers, do: call(peer, OnPeer, :connect, [Enum.map(peers, & &1.node)])

    peers
    |> Enum.map(&Task.async(fn -> Peer.start_app(&1) end))
    |> Task.await_many(60_000)

    %{peers: peers}
  end

  defp cursor(peer), do: call(peer, :persistent_term, :get, [@key, nil])

  test "deleting a pool erases its cursor on every node", %{peers: [n1, n2] = peers} do
    assert call(n1, OnPeer, :insert_pool, []) == :ok
    assert {:ok, _} = call(n1, OnPeer, :allocate, ["mac-a"])
    assert {:ok, _} = call(n2, OnPeer, :allocate, ["mac-b"])
    for peer <- peers, do: assert(cursor(peer))

    assert call(n1, Shatter.Store, :delete_pool, [:cluster_test_pool]) == :ok

    assert cursor(n1) == nil
    eventually(fn -> cursor(n2) == nil end)

    # Re-created with the same id, the pool allocates again from fresh cursors.
    assert call(n2, OnPeer, :insert_pool, []) == :ok
    assert {:ok, _} = call(n2, OnPeer, :allocate, ["mac-c"])
    assert cursor(n2)
  end
end
