defmodule Shatter.Store.Schema do
  @moduledoc false
  # Getting the Shatter tables loaded on this node: cluster formation on a
  # named node, local RAM tables on an unnamed one, table migration, and the
  # majority setting. Run by the Shatter.Store process; see Shatter.Store for
  # the public functions.

  require Logger

  alias Shatter.Cluster.Formation
  alias Shatter.Store.{Mnesia, Records}

  import Mnesia, only: [safe: 2]

  @default_formation_window_ms 5_000
  @default_force_load_after_ms 30_000

  @doc """
  Blocks until this node has the tables loaded. A named node forms or joins
  a cluster; an unnamed node cannot be part of one, and Mnesia keeps no disc
  copies for it: local RAM tables, no majority.
  """
  @spec setup(keyword()) :: :ok
  def setup(config) do
    if Node.alive?() do
      form_cluster(Keyword.get(config, :table_type, :disc_copies), config)
    else
      ensure_local_tables(:ram_copies)
    end
  end

  @doc "See `Shatter.Store.peer_up/1`."
  @spec peer_up(node()) :: :ok
  def peer_up(peer) do
    if Node.alive?() and running?() do
      ensure_majority()

      if peer not in :mnesia.system_info(:db_nodes) and remote_state(peer) == :ready do
        Logger.error(
          "Mnesia: #{peer} runs a separate Shatter cluster with its own tables, and two clusters cannot be merged. " <>
            "Stop it, delete its Mnesia directory and start it again to join this one.",
          peer: peer
        )
      end
    end

    :ok
  end

  @doc "See `Shatter.Store.local_state/0`."
  @spec local_state() :: Formation.peer_state() | :not_shatter
  def local_state do
    cond do
      Process.whereis(Shatter.Store) == nil -> :not_shatter
      not running?() -> :loading
      not has_tables?() -> :fresh
      Enum.all?(Mnesia.tables(), &loaded_here?/1) -> :ready
      true -> :loading
    end
  end

  defp running?, do: safe(fn -> :mnesia.system_info(:is_running) end, :no) == :yes

  defp loaded_here?(table),
    do: safe(fn -> :mnesia.table_info(table, :where_to_read) end, :nowhere) == node()

  @doc "See `Shatter.Store.await_tables/1`."
  @spec await_tables(keyword()) :: :ok
  def await_tables(config) do
    force_after = Keyword.get(config, :force_load_after_ms, @default_force_load_after_ms)
    await_tables(System.monotonic_time(:millisecond) + force_after, force_after)
  end

  defp await_tables(force_at, force_after) do
    case :mnesia.wait_for_tables(Mnesia.tables(), min(5_000, max(force_after, 100))) do
      :ok ->
        :ok

      {:timeout, missing} ->
        if System.monotonic_time(:millisecond) >= force_at do
          Logger.warning(
            "Mnesia: no peer loaded #{inspect(missing)} within #{force_after} ms; loading this node's copy"
          )

          Enum.each(missing, &:mnesia.force_load_table/1)
        else
          Logger.info("Mnesia: waiting for a peer to load #{inspect(missing)}")
        end

        await_tables(force_at, force_after)

      {:error, reason} ->
        raise "Mnesia wait_for_tables failed: #{inspect(reason)}"
    end
  end

  # ── Cluster formation (named nodes) ────────────────────────────────────────

  # Blocks until this node has loaded the tables: from its own disc copy or a
  # peer's, by joining a peer that has them, or by creating them. The decision
  # is Shatter.Cluster.Formation.plan/4; this runs it until it is done, woken
  # up by node up/down events or a short poll.
  defp form_cluster(table_type, config) do
    window = Keyword.get(config, :formation_window_ms, @default_formation_window_ms)
    deadline = System.monotonic_time(:millisecond) + window
    :ok = :net_kernel.monitor_nodes(true)

    try do
      formation_loop(table_type, deadline, config)
    after
      :net_kernel.monitor_nodes(false)
      flush_node_events()
    end
  end

  defp formation_loop(table_type, deadline, config) do
    local = if has_tables?(), do: :has_tables, else: :fresh
    window_elapsed? = System.monotonic_time(:millisecond) >= deadline

    case Formation.plan(node(), local, peer_states(), window_elapsed?) do
      :load_local ->
        Logger.info("Mnesia: loading the tables (this node's disc copy, or a peer's)")
        await_tables(config)
        migrate_table(:pools)
        ensure_majority()
        log_ready()

      {:join, peers} ->
        join_or_retry(peers, table_type, deadline, config)

      :create ->
        create_cluster_tables(table_type, config)

      :wait ->
        wait_for_node_event(500)
        formation_loop(table_type, deadline, config)
    end
  end

  defp join_or_retry(peers, table_type, deadline, config) do
    case join(peers, table_type, config) do
      :ok ->
        log_ready()

      {:error, reason} ->
        Logger.warning("Mnesia: joining #{inspect(peers)} failed, retrying: #{inspect(reason)}")
        wait_for_node_event(1_000)
        formation_loop(table_type, deadline, config)
    end
  end

  defp create_cluster_tables(table_type, config) do
    Logger.info("Mnesia: no Shatter peer has the tables; creating them on this node")
    :ok = ensure_schema_copy(table_type) |> ok!("disc schema")

    create_table(:leases, [
      {:attributes, Records.lease_attrs()},
      {:index, [:mac]},
      {table_type, [node()]},
      {:majority, true}
    ])

    create_table(:pools, [
      {:attributes, Records.pool_attrs()},
      {table_type, [node()]},
      {:majority, true}
    ])

    await_tables(config)
    log_ready()
  end

  defp log_ready do
    Logger.info(
      "Mnesia: tables ready, replicas on #{inspect(Enum.sort(:mnesia.table_info(:leases, :all_nodes)))}"
    )
  end

  # A fresh node joins: connect Mnesia to the cluster (which merges this node's
  # empty schema into the cluster's), keep the schema on disc, then add a
  # replica of each table on this node.
  defp join(peers, table_type, config) do
    Logger.info("Mnesia: joining the cluster through #{inspect(peers)}")

    with {:ok, [_ | _]} <- :mnesia.change_config(:extra_db_nodes, peers),
         :ok <- ensure_schema_copy(table_type),
         :ok <- add_table_copies(table_type) do
      await_tables(config)
      ensure_majority()
    else
      {:ok, []} -> {:error, :no_peer_connected}
      {:error, _} = error -> error
    end
  end

  defp ensure_schema_copy(:disc_copies) do
    # Mnesia creates its directory, but not missing parents of it.
    File.mkdir_p!(:mnesia.system_info(:directory))

    case :mnesia.change_table_copy_type(:schema, node(), :disc_copies) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, :schema, _node, :disc_copies}} -> :ok
      {:aborted, reason} -> {:error, {:schema, reason}}
    end
  end

  defp ensure_schema_copy(_ram_copies), do: :ok

  defp add_table_copies(table_type) do
    Enum.reduce_while(Mnesia.tables(), :ok, fn table, :ok ->
      case :mnesia.add_table_copy(table, node(), table_type) do
        {:atomic, :ok} -> {:cont, :ok}
        {:aborted, {:already_exists, ^table, _node}} -> {:cont, :ok}
        {:aborted, reason} -> {:halt, {:error, {:add_table_copy, table, reason}}}
      end
    end)
  end

  defp ok!(:ok, _what), do: :ok

  defp ok!({:error, reason}, what),
    do: raise("Mnesia: could not set up the #{what}: #{inspect(reason)}")

  # Writes to a table with majority need a strict majority of its replicas, so
  # a node cut off in a minority partition cannot allocate. Tables are created
  # with it; this catches tables created before clustering existed. Changing it
  # is a schema transaction that needs every replica, so it may have to wait
  # for a later peer_up.
  defp ensure_majority do
    for table <- Mnesia.tables(),
        safe(fn -> :mnesia.table_info(table, :majority) end, true) != true do
      case :mnesia.change_table_majority(table, true) do
        {:atomic, :ok} ->
          Logger.info("Mnesia: majority enabled on #{inspect(table)}")

        {:aborted, reason} ->
          Logger.warning(
            "Mnesia: could not enable majority on #{inspect(table)} yet: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  defp has_tables? do
    tables = safe(fn -> :mnesia.system_info(:tables) end, [])
    Enum.all?(Mnesia.tables(), &(&1 in tables))
  end

  defp peer_states do
    for peer <- Node.list(),
        state = remote_state(peer),
        state in [:ready, :loading, :fresh],
        do: {peer, state}
  end

  # Peers are asked through Shatter.Store, the module every version has.
  defp remote_state(peer) do
    :erpc.call(peer, Shatter.Store, :local_state, [], 2_000)
  catch
    _kind, _reason -> :not_shatter
  end

  defp wait_for_node_event(timeout) do
    receive do
      {:nodeup, _node} -> :ok
      {:nodedown, _node} -> :ok
    after
      timeout -> :ok
    end
  end

  defp flush_node_events do
    receive do
      {:nodeup, _node} -> flush_node_events()
      {:nodedown, _node} -> flush_node_events()
    after
      0 -> :ok
    end
  end

  # ── Local tables (unnamed nodes) ───────────────────────────────────────────

  defp ensure_local_tables(table_type) do
    create_table(:leases, [
      {:attributes, Records.lease_attrs()},
      {:index, [:mac]},
      {table_type, [node()]}
    ])

    create_table(:pools, [{:attributes, Records.pool_attrs()}, {table_type, [node()]}])

    case :mnesia.wait_for_tables(Mnesia.tables(), 5_000) do
      :ok -> :ok
      {:timeout, tables} -> raise "Mnesia tables timed out waiting: #{inspect(tables)}"
      {:error, reason} -> raise "Mnesia wait_for_tables failed: #{inspect(reason)}"
    end
  end

  defp create_table(name, opts) do
    case :mnesia.create_table(name, opts) do
      {:atomic, :ok} ->
        :ok

      {:aborted, {:already_exists, ^name}} ->
        migrate_table(name)

      {:aborted, reason} ->
        raise "failed to create Mnesia table #{inspect(name)}: #{inspect(reason)}"
    end
  end

  defp migrate_table(:pools) do
    if :mnesia.table_info(:pools, :attributes) == Records.old_pool_attrs() do
      case :mnesia.transform_table(:pools, &Records.migrate_old_pool/1, Records.pool_attrs()) do
        {:atomic, :ok} -> :ok
        {:aborted, reason} -> raise "pools table migration failed: #{inspect(reason)}"
      end
    else
      :ok
    end
  end

  defp migrate_table(_name), do: :ok
end
