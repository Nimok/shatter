defmodule Shatter.Cluster.Recovery do
  @moduledoc """
  Which side of a healed partition keeps its data: the pure decision behind
  `Shatter.Cluster.Healer`.

  After a network partition, Mnesia on each side has run on its own. When the
  network comes back, Mnesia reports `{:inconsistent_database, _, peer}` and
  does not merge the two sides: each keeps running on its own copy. Shatter's
  tables have `majority: true`, so only a side that had a strict majority of
  the replicas could write while partitioned. Its copy is therefore complete,
  and the other side's copy can only be missing writes. The minority node
  throws its copy away and reloads the tables from the majority.

  Each node compares itself with a peer it is connected to but not running
  Mnesia together with:

    * a node that has a majority, or whose Mnesia is stopped, keeps its data;
    * a node without a majority reloads from a peer that has one;
    * when neither has a majority (for example, one of three nodes is still
      down), the node that lost its majority more recently could write for
      longer and keeps its data; the other reloads from it. A node that never
      lost a majority while running (`nil`) counts as the oldest. On a tie, the
      smaller node name keeps its data.
  """

  @type status :: :running | :no_majority | :stopped

  @typedoc """
  A node's view of itself: its Mnesia status (`Shatter.Store.mnesia_status/0`)
  and when it last went from having a majority to not having one (system time
  in milliseconds), or `nil` if it has not.
  """
  @type info :: %{node: node(), status: status(), lost_majority_at: integer() | nil}

  @doc "`:keep`, or `{:reload_from, peer}` when `me` should reload the tables from `peer`."
  @spec decide(info(), info()) :: :keep | {:reload_from, node()}
  def decide(%{status: :stopped}, _peer), do: :keep
  def decide(_me, %{status: :stopped}), do: :keep
  def decide(%{status: :running}, _peer), do: :keep
  def decide(%{status: :no_majority}, %{status: :running, node: peer}), do: {:reload_from, peer}

  def decide(%{status: :no_majority} = me, %{status: :no_majority} = peer) do
    if fresher?(peer, me), do: {:reload_from, peer.node}, else: :keep
  end

  # Did `a` lose its majority after `b` (so it holds the newer data)?
  defp fresher?(a, b) do
    case {a.lost_majority_at, b.lost_majority_at} do
      {same, same} -> a.node < b.node
      {nil, _} -> false
      {_, nil} -> true
      {ta, tb} -> ta > tb
    end
  end
end
