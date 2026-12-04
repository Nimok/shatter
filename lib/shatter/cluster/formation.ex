defmodule Shatter.Cluster.Formation do
  @moduledoc """
  How a starting node gets its copy of the Shatter tables: the pure decision
  behind `Shatter.Store`'s start-up on a named (distributed) node.

  Two nodes that each create their own `:leases` and `:pools` tables cannot be
  merged later (Mnesia refuses to merge two schemas that both define a table),
  so exactly one node creates the tables and every other node joins it:

    1. A node whose Mnesia schema already has the tables (a restart with its
       disc data) loads them: `:load_local`. Mnesia fetches them from a peer
       that stayed up, or from disc if this node went down last.
    2. Otherwise, if any connected peer already has the tables loaded
       (`:ready`), the node joins it: `{:join, ready_peers}`.
    3. If a peer is still loading its tables from disc (`:loading`), the node
       waits for it to become ready rather than create a second cluster.
    4. Among fresh nodes (no tables anywhere), only the one with the smallest
       node name creates, and only once the formation window has elapsed, so
       peers starting at about the same time have had a chance to connect.
       Every other fresh node waits until a peer is `:ready`, then joins.

  Rule 4 is deterministic: all fresh nodes that can see each other agree on
  who creates. Nodes that cannot see each other within the window each create
  their own cluster; see the README for that limitation.
  """

  @typedoc "What a peer reports through `Shatter.Store.local_state/0`."
  @type peer_state :: :ready | :loading | :fresh

  @typedoc "Whether this node's Mnesia schema already defines the Shatter tables."
  @type local_state :: :has_tables | :fresh

  @type plan :: :load_local | {:join, [node()]} | :create | :wait

  @doc """
  Decides the next step for node `me`, given its own state, the state of each
  connected peer that runs Shatter, and whether the formation window has
  elapsed. Peers to join are returned sorted.
  """
  @spec plan(node(), local_state(), [{node(), peer_state()}], boolean()) :: plan()
  def plan(_me, :has_tables, _peers, _window_elapsed?), do: :load_local

  def plan(me, :fresh, peers, window_elapsed?) do
    ready = for {node, :ready} <- peers, do: node
    loading? = Enum.any?(peers, &match?({_, :loading}, &1))
    fresh = for {node, :fresh} <- peers, do: node

    cond do
      ready != [] -> {:join, Enum.sort(ready)}
      loading? -> :wait
      window_elapsed? and me == Enum.min([me | fresh]) -> :create
      true -> :wait
    end
  end
end
