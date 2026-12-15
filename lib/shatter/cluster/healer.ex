defmodule Shatter.Cluster.Healer do
  @moduledoc """
  Recovers this node after a network partition, without manual steps.

  While partitioned, only the side with a majority of the replicas can write
  (both tables have `majority: true`). When the network comes back, Mnesia does
  not merge the two sides: it reports `{:inconsistent_database, context, peer}`
  (a `:system` event) and each side keeps running on its own copy. The healer
  finds such peers (from that event, and by checking every second for a
  connected replica node that Mnesia is not running together with) and asks
  `Shatter.Cluster.Recovery.decide/2` which side keeps its data. A node on the
  minority side then reloads the tables from the majority:

    1. `:mnesia.set_master_nodes/1` to the majority's running nodes, so the
       next load takes the tables from them and ignores the local copy;
    2. restart Mnesia (`:mnesia.stop/0`, `:mnesia.start/0`) and wait for the
       tables (`Shatter.Store.await_tables/1`);
    3. clear the master nodes again.

  The restart takes a moment, during which this node answers no DHCP (the
  minority node could not allocate anyway). Afterwards it is part of the
  majority again and serves as before. Each reload emits
  `[:shatter, :partition, :healed]`.

  The healer also records when this node last lost its majority (see
  `info/0`), which decides the case where neither side has a majority.

  It only runs on a named node; on an unnamed node `start_link/1` returns
  `:ignore`. The check interval is `config :shatter, Shatter.Cluster.Healer,
  interval_ms: ...` (default 1 s).

  Partition healing assumes the kernel option `prevent_overlapping_partitions`
  is `false`. With the default (`true`), `:global` disconnects healthy nodes
  from each other while a partition heals, which splits the majority too; the
  healer still converges, but with needless reloads. A warning is logged at
  start-up when the option is not `false`.
  """

  use GenServer

  require Logger

  alias Shatter.{Store, Telemetry}
  alias Shatter.Cluster.Recovery

  @lost_key {__MODULE__, :lost_majority_at}
  @default_interval_ms 1_000

  def start_link(opts \\ []) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  This node's `t:Shatter.Cluster.Recovery.info/0`. Peers read it over `:erpc`;
  it is a plain function, not a call to the healer, so two healers can ask each
  other at the same time.
  """
  @spec info() :: Recovery.info()
  def info do
    %{
      node: node(),
      status: Store.mnesia_status(),
      lost_majority_at: :persistent_term.get(@lost_key, nil)
    }
  end

  @impl true
  def init(opts) do
    if Node.alive?() do
      configured =
        Application.get_env(:shatter, __MODULE__, [])
        |> Keyword.get(:interval_ms, @default_interval_ms)

      warn_unless_overlapping_partitions_disabled()
      subscribe()
      send(self(), :tick)

      {:ok,
       %{interval_ms: Keyword.get(opts, :interval_ms, configured), status: Store.mnesia_status()}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info({:mnesia_system_event, {:inconsistent_database, context, peer}}, state) do
    Logger.warning("Mnesia: inconsistent database with #{peer} (#{context}): a partition healed",
      peer: peer
    )

    {:noreply, state |> track() |> evaluate([peer])}
  end

  def handle_info({:mnesia_system_event, {:mnesia_down, _node}}, state),
    do: {:noreply, track(state)}

  def handle_info(:tick, state) do
    state = state |> track() |> evaluate(unmerged_peers())
    Process.send_after(self(), :tick, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Majority tracking ──────────────────────────────────────────────────────

  defp track(state) do
    status = Store.mnesia_status()

    case {state.status, status} do
      {:running, :no_majority} ->
        :persistent_term.put(@lost_key, System.os_time(:millisecond))

        Logger.warning(
          "Cluster: this node lost its majority; it will not allocate until it is back with a majority"
        )

      {:no_majority, :running} ->
        Logger.info("Cluster: majority regained")

      _ ->
        :ok
    end

    %{state | status: status}
  end

  # Connected replica nodes that Mnesia here is not running together with: the
  # other side of a healed partition (or a peer that is still starting up,
  # which decide/2 leaves alone).
  defp unmerged_peers do
    all = safe(fn -> :mnesia.table_info(:leases, :all_nodes) end, [])
    running = safe(fn -> :mnesia.system_info(:running_db_nodes) end, [])
    Enum.filter(Node.list() -- running, &(&1 in all))
  end

  # ── Recovery ───────────────────────────────────────────────────────────────

  defp evaluate(state, []), do: state

  defp evaluate(state, peers) do
    me = info()

    Enum.reduce_while(peers, state, fn peer, state ->
      with {:ok, peer_info} <- remote(peer, __MODULE__, :info, []),
           {:reload_from, from} <- Recovery.decide(me, peer_info) do
        {:halt, reload(from, state)}
      else
        _ -> {:cont, state}
      end
    end)
  end

  defp reload(from, state) do
    all = safe(fn -> :mnesia.table_info(:leases, :all_nodes) end, [])

    masters =
      case remote(from, :mnesia, :system_info, [:running_db_nodes]) do
        {:ok, nodes} when is_list(nodes) -> Enum.filter(nodes, &(&1 in all and &1 != node()))
        _ -> []
      end
      |> case do
        [] -> [from]
        nodes -> Enum.sort(nodes)
      end

    Logger.warning(
      "Cluster: this node was on the minority side of a partition; reloading the tables from #{inspect(masters)}"
    )

    try do
      :ok = :mnesia.set_master_nodes(masters)
      :stopped = :mnesia.stop()
      :ok = :mnesia.start()
      Store.await_tables()
      Telemetry.partition_healed(masters)

      Logger.info(
        "Cluster: tables reloaded from #{inspect(masters)}; Mnesia status #{Store.mnesia_status()}"
      )
    catch
      kind, reason ->
        Logger.error(
          "Cluster: reloading the tables failed, will retry: #{Exception.format(kind, reason, __STACKTRACE__)}"
        )
    after
      # Whatever happened, leave Mnesia running and loading normally again.
      :mnesia.start()
      :mnesia.set_master_nodes([])
      subscribe()
      flush_inconsistency_events()
    end

    track(%{state | status: :stopped})
  end

  defp subscribe do
    case :mnesia.subscribe(:system) do
      {:ok, _node} ->
        :ok

      {:error, reason} ->
        Logger.warning("Cluster: could not subscribe to Mnesia system events: #{inspect(reason)}")
    end
  end

  # Events raised before the reload are about the copy that was just replaced.
  defp flush_inconsistency_events do
    receive do
      {:mnesia_system_event, {:inconsistent_database, _, _}} -> flush_inconsistency_events()
    after
      0 -> :ok
    end
  end

  defp warn_unless_overlapping_partitions_disabled do
    if Application.get_env(:kernel, :prevent_overlapping_partitions, true) != false do
      Logger.warning(
        "Cluster: the kernel option prevent_overlapping_partitions is not false; when a partition heals, " <>
          ":global may disconnect healthy nodes. Start the node with --erl \"-kernel prevent_overlapping_partitions false\"."
      )
    end
  end

  defp remote(node, m, f, a) do
    {:ok, :erpc.call(node, m, f, a, 2_000)}
  catch
    _kind, _reason -> :error
  end

  defp safe(fun, fallback) do
    fun.()
  catch
    :exit, _ -> fallback
  end
end
