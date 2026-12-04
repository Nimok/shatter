defmodule Shatter.Cluster.NodeMonitor do
  @moduledoc """
  Reports cluster membership changes seen by this node. Subscribes with
  `:net_kernel.monitor_nodes/1`; for each `{:nodeup, node}` / `{:nodedown, node}`
  it logs the change (with `node` as Logger metadata) and emits
  `[:shatter, :cluster, :node_up]` / `[:shatter, :cluster, :node_down]`
  (see `Shatter.Telemetry`).

  On `nodeup` it also tells `Shatter.Store` (`Shatter.Store.peer_up/1`), which
  checks the new peer against the Mnesia cluster. A node that joins the
  cluster drives its own Mnesia join while it starts (see
  `Shatter.Cluster.Formation`); discovery is `Shatter.Cluster`'s job.
  """

  use GenServer

  require Logger

  alias Shatter.Telemetry

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, :ok, opts)

  @impl true
  def init(:ok) do
    :ok = :net_kernel.monitor_nodes(true)
    {:ok, %{}}
  end

  @impl true
  def handle_info({:nodeup, node}, state) do
    Logger.info("Cluster: node joined", peer: node)
    Telemetry.node_up(node)
    Shatter.Store.peer_up(node)
    {:noreply, state}
  end

  def handle_info({:nodedown, node}, state) do
    Logger.warning("Cluster: node left", peer: node)
    Telemetry.node_down(node)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
