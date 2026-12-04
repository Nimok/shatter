defmodule Shatter.Cluster do
  @moduledoc """
  Node discovery: a thin wrapper around `libcluster`'s `Cluster.Supervisor`.

  The topologies come from `config :libcluster, topologies: ...`, which
  `config/runtime.exs` builds from the environment:

    * `SHATTER_CLUSTER_STRATEGY=gossip` (the default outside tests) —
      `Cluster.Strategy.Gossip`: UDP multicast heartbeats, so nodes on one
      machine or one LAN find each other without any configuration.
    * `SHATTER_CLUSTER_STRATEGY=epmd` with `SHATTER_CLUSTER_HOSTS=a@host1,b@host2` —
      `Cluster.Strategy.Epmd`: connects to a fixed list of nodes, and retries
      every few seconds, so nodes reconnect after a partition. Setting
      `SHATTER_CLUSTER_HOSTS` alone selects this strategy. Useful where
      multicast is unreliable, such as Docker networks.
    * `SHATTER_CLUSTER_STRATEGY=none` — no discovery (the test default).

  An unnamed node (`nonode@nohost`) cannot connect to anything, so no topology
  is started for it. Forming the Mnesia cluster once nodes are connected is
  `Shatter.Store`'s job.
  """

  def child_spec(_opts) do
    topologies = if Node.alive?(), do: Application.get_env(:libcluster, :topologies, []), else: []

    %{
      id: __MODULE__,
      start: {Cluster.Supervisor, :start_link, [[topologies, [name: __MODULE__]]]},
      type: :supervisor
    }
  end
end
