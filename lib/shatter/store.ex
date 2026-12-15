defmodule Shatter.Store do
  @moduledoc false

  use GenServer

  require Logger

  import Bitwise, only: [&&&: 2]

  alias Shatter.{Lease, Pool}

  # ── Lifecycle ──────────────────────────────────────────────────────────────

  @tables [:leases, :pools]

  @lease_attrs [
    :ip,
    :mac,
    :expires_at,
    :state,
    :hostname,
    :client_id,
    :requested_options,
    :granted_by_node
  ]
  @pool_attrs [
    :id,
    :range_start,
    :range_end,
    :subnet_mask,
    :gateway,
    :dns_servers,
    :lease_duration_seconds,
    :local
  ]
  @old_pool_attrs [
    :id,
    :range_start,
    :range_end,
    :subnet_mask,
    :gateway,
    :dns_servers,
    :lease_duration_seconds
  ]

  @default_formation_window_ms 5_000
  @default_force_load_after_ms 30_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, :ok, opts)

  @doc """
  Tells the store that `node` connected (called by `Shatter.Cluster.NodeMonitor`).
  The store re-applies the tables' majority setting if an earlier attempt could
  not reach every replica, and reports a peer that runs a separate Shatter
  cluster, which cannot be merged with this one.
  """
  @spec peer_up(node()) :: :ok
  def peer_up(node), do: GenServer.cast(__MODULE__, {:peer_up, node})

  @doc """
  This node's part in cluster formation, as seen by a peer through `:erpc`
  (see `Shatter.Cluster.Formation`):

    * `:ready` — the Shatter tables are loaded on this node; a new node can join through it.
    * `:loading` — the schema has the tables but they are not loaded here yet,
      or Mnesia is restarting: wait for it rather than create new tables.
    * `:fresh` — no Shatter tables in this node's schema.
    * `:not_shatter` — the Shatter store is not running on this node.
  """
  @spec local_state() :: Shatter.Cluster.Formation.peer_state() | :not_shatter
  def local_state do
    cond do
      Process.whereis(__MODULE__) == nil ->
        :not_shatter

      safe(fn -> :mnesia.system_info(:is_running) end, :no) != :yes ->
        :loading

      not has_tables?() ->
        :fresh

      Enum.all?(
        @tables,
        &(safe(fn -> :mnesia.table_info(&1, :where_to_read) end, :nowhere) == node())
      ) ->
        :ready

      true ->
        :loading
    end
  end

  @impl true
  def init(:ok) do
    config = Application.get_env(:shatter, __MODULE__, [])

    if Node.alive?() do
      :ok = form_cluster(Keyword.get(config, :table_type, :disc_copies), config)
    else
      # An unnamed node cannot be part of a cluster, and Mnesia keeps no disc
      # copies for it: local RAM tables, no majority.
      :ok = ensure_local_tables(:ram_copies)
    end

    {:ok, %{}}
  end

  @impl true
  def handle_cast({:peer_up, peer}, state) do
    if Node.alive?() and safe(fn -> :mnesia.system_info(:is_running) end, :no) == :yes do
      ensure_majority()

      if peer not in :mnesia.system_info(:db_nodes) and remote_state(peer) == :ready do
        Logger.error(
          "Mnesia: #{peer} runs a separate Shatter cluster with its own tables, and two clusters cannot be merged. " <>
            "Stop it, delete its Mnesia directory and start it again to join this one.",
          peer: peer
        )
      end
    end

    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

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

    case Shatter.Cluster.Formation.plan(node(), local, peer_states(), window_elapsed?) do
      :load_local ->
        Logger.info("Mnesia: loading the tables (this node's disc copy, or a peer's)")
        await_tables(config)
        migrate_table(:pools, [])
        ensure_majority()
        log_ready()

      {:join, peers} ->
        case join(peers, table_type, config) do
          :ok ->
            log_ready()

          {:error, reason} ->
            Logger.warning(
              "Mnesia: joining #{inspect(peers)} failed, retrying: #{inspect(reason)}"
            )

            wait_for_node_event(1_000)
            formation_loop(table_type, deadline, config)
        end

      :create ->
        Logger.info("Mnesia: no Shatter peer has the tables; creating them on this node")
        :ok = ensure_schema_copy(table_type) |> ok!("disc schema")

        create_table(:leases, [
          {:attributes, @lease_attrs},
          {:index, [:mac]},
          {table_type, [node()]},
          {:majority, true}
        ])

        create_table(:pools, [
          {:attributes, @pool_attrs},
          {table_type, [node()]},
          {:majority, true}
        ])

        await_tables(config)
        log_ready()

      :wait ->
        wait_for_node_event(500)
        formation_loop(table_type, deadline, config)
    end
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
    Enum.reduce_while(@tables, :ok, fn table, :ok ->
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

  @doc """
  Waits until both Shatter tables are loaded on this node. Mnesia loads a
  table from an active replica on another node, or from disc if this node was
  the last replica to go down. When no peer has loaded them within
  `:force_load_after_ms` (config of `Shatter.Store`, default 30 s), for example
  because the whole cluster went down at once, the local copy is loaded with
  `:mnesia.force_load_table/1`. That only makes the data readable: writes still
  need a majority of the replicas.
  """
  @spec await_tables(keyword()) :: :ok
  def await_tables(config \\ Application.get_env(:shatter, __MODULE__, [])) do
    force_after = Keyword.get(config, :force_load_after_ms, @default_force_load_after_ms)
    await_tables(System.monotonic_time(:millisecond) + force_after, force_after)
  end

  defp await_tables(force_at, force_after) do
    case :mnesia.wait_for_tables(@tables, min(5_000, max(force_after, 100))) do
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

  # Writes to a table with majority need a strict majority of its replicas, so
  # a node cut off in a minority partition cannot allocate. Tables are created
  # with it; this catches tables created before clustering existed. Changing it
  # is a schema transaction that needs every replica, so it may have to wait
  # for a later peer_up.
  defp ensure_majority do
    for table <- @tables, safe(fn -> :mnesia.table_info(table, :majority) end, true) != true do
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
    Enum.all?(@tables, &(&1 in tables))
  end

  defp peer_states do
    for peer <- Node.list(),
        state = remote_state(peer),
        state in [:ready, :loading, :fresh],
        do: {peer, state}
  end

  defp remote_state(peer) do
    :erpc.call(peer, __MODULE__, :local_state, [], 2_000)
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
    create_table(:leases, [{:attributes, @lease_attrs}, {:index, [:mac]}, {table_type, [node()]}])
    create_table(:pools, [{:attributes, @pool_attrs}, {table_type, [node()]}])

    case :mnesia.wait_for_tables(@tables, 5_000) do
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
        migrate_table(name, opts)

      {:aborted, reason} ->
        raise "failed to create Mnesia table #{inspect(name)}: #{inspect(reason)}"
    end
  end

  defp migrate_table(:pools, _opts) do
    case :mnesia.table_info(:pools, :attributes) do
      @old_pool_attrs ->
        case :mnesia.transform_table(
               :pools,
               fn {_, id, rs, re, sm, gw, dns, dur} ->
                 {:pools, id, rs, re, sm, gw, dns, dur, true}
               end,
               @pool_attrs
             ) do
          {:atomic, :ok} -> :ok
          {:aborted, reason} -> raise "pools table migration failed: #{inspect(reason)}"
        end

      _ ->
        :ok
    end
  end

  defp migrate_table(_name, _opts), do: :ok

  # ── Transactions ───────────────────────────────────────────────────────────

  @doc """
  Runs `fun` in a Mnesia transaction: `{:ok, result}` or `{:error, reason}`.

  Every transaction in Shatter (here and in `Shatter.Allocator`) goes through
  this function, so quorum loss is detected in one place: when Mnesia aborts
  with `{:no_majority, table}` (a table with `majority` set whose replicas this
  node cannot reach a majority of), it logs a warning, emits
  `[:shatter, :partition, :quorum_lost]` and returns `{:error, :no_majority}`.

  Mnesia checks majority when a transaction takes a write lock, so reads still
  succeed on a node in a minority partition; any write is refused.
  """
  @spec transaction((-> result)) :: {:ok, result} | {:error, :no_majority} | {:error, term()}
        when result: term()
  def transaction(fun), do: fun |> :mnesia.transaction() |> transaction_result()

  # Like transaction/1, but the transaction is never restarted: where Mnesia
  # would restart it (a lock conflict it loses under wait-die, a node going
  # down mid-commit), it returns {:error, :nomore} at once.
  defp transaction_once(fun), do: fun |> :mnesia.transaction(0) |> transaction_result()

  defp transaction_result(outcome) do
    case outcome do
      {:atomic, result} ->
        {:ok, result}

      {:aborted, {:no_majority, table}} ->
        Logger.warning(
          "Mnesia: quorum lost, no majority for table #{inspect(table)}; transaction aborted"
        )

        Shatter.Telemetry.quorum_lost()
        {:error, :no_majority}

      {:aborted, reason} ->
        {:error, reason}
    end
  end

  # ── Lease API ──────────────────────────────────────────────────────────────

  @spec insert_lease(Lease.t()) :: :ok | {:error, term()}
  def insert_lease(%Lease{} = lease) do
    case txn(fn -> :mnesia.write(lease_to_record(lease)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec get_lease_by_ip(:inet.ip4_address()) ::
          {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def get_lease_by_ip(ip) do
    case txn(fn -> :mnesia.read(:leases, ip) end) do
      {:ok, [record]} -> {:ok, record_to_lease(record)}
      {:ok, []} -> {:error, :not_found}
      err -> err
    end
  end

  @spec update_lease(Lease.t()) :: :ok | {:error, term()}
  def update_lease(%Lease{} = lease), do: insert_lease(lease)

  @spec delete_lease(:inet.ip4_address()) :: :ok | {:error, term()}
  def delete_lease(ip) do
    case txn(fn -> :mnesia.delete(:leases, ip, :write) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list_leases() :: {:ok, [Lease.t()]} | {:error, term()}
  def list_leases do
    case txn(fn -> :mnesia.match_object({:leases, :_, :_, :_, :_, :_, :_, :_, :_}) end) do
      {:ok, records} -> {:ok, Enum.map(records, &record_to_lease/1)}
      err -> err
    end
  end

  @spec get_lease_by_mac(binary()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def get_lease_by_mac(mac) do
    case txn(fn -> :mnesia.index_read(:leases, mac, :mac) end) do
      {:ok, []} ->
        {:error, :not_found}

      {:ok, [record]} ->
        {:ok, record_to_lease(record)}

      {:ok, records} ->
        {:ok, records |> Enum.map(&record_to_lease/1) |> Enum.max_by(& &1.expires_at, DateTime)}

      err ->
        err
    end
  end

  # Records per transaction in delete_expired/1.
  @sweep_batch 100

  @doc """
  Deletes every lease that is reclaimable at `now`: its `expires_at` is before
  `now`, or its state is `:expired`. Returns the deleted leases.

  It takes no table lock. A dirty `select` with a match spec finds the
  candidates in the local replica without copying the rest of the table. They
  are then deleted in transactions of up to #{@sweep_batch} records, each read
  again under its record write lock and deleted only if it is still
  reclaimable: a lease renewed or re-offered since the select is kept.
  Concurrent callers (for example the reapers on several nodes) may pick the
  same candidates; whoever comes second finds them gone.

  The sweep gives way to allocations. Its transactions are never restarted: a
  batch that loses a lock conflict to an allocation is retried once record by
  record, and a record still contested is skipped and left to the next sweep
  (an allocation reusing a lapsed record is about to overwrite it anyway).
  Restarting instead let the sweep and the allocations that reuse lapsed
  records restart each other over and over, with Mnesia's backoff growing on
  every retry: under saturating load a large sweep took a minute and stalled
  allocations for tens of seconds. Candidates are also checked with a dirty
  read just before their batch, so records reused since the select are not
  locked at all.

  A full-table `select` under a table write lock, as this used to be, stalled
  every allocation for as long as it took to copy the whole table into the
  calling process, and on a node with 100,000s of leases that was hundreds of
  milliseconds once a minute (issue #28).

  `{:error, reason, deleted}` when a transaction aborts for any other reason
  (e.g. `:no_majority`): `deleted` are the leases the batches committed before
  it deleted, which stay deleted.
  """
  @spec delete_expired(DateTime.t()) :: {:ok, [Lease.t()]} | {:error, term(), [Lease.t()]}
  def delete_expired(%DateTime{} = now) do
    case expired_candidates(now) do
      {:ok, ips} ->
        ips
        |> Enum.chunk_every(@sweep_batch)
        |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
          case delete_batch(batch, now) do
            {:ok, deleted} -> {:cont, {:ok, deleted ++ acc}}
            {:error, reason, deleted} -> {:halt, {:error, reason, deleted ++ acc}}
          end
        end)

      {:error, reason} ->
        {:error, reason, []}
    end
  end

  defp delete_batch(ips, now),
    do: ips |> Enum.filter(&dirty_reclaimable?(&1, now)) |> delete_reclaimable(now)

  @doc false
  # The locked half of delete_expired/1, for one batch of candidate IPs (in
  # tests, a stale list of candidates). Each record is read again under its
  # write lock and deleted only if it is still reclaimable at `now`.
  @spec delete_reclaimable([:inet.ip4_address()], DateTime.t()) ::
          {:ok, [Lease.t()]} | {:error, term(), [Lease.t()]}
  def delete_reclaimable([], _now), do: {:ok, []}

  def delete_reclaimable(ips, now) do
    case transaction_once(fn -> Enum.flat_map(ips, &delete_if_reclaimable(&1, now)) end) do
      {:ok, deleted} -> {:ok, deleted}
      {:error, :nomore} -> delete_one_by_one(ips, now)
      {:error, reason} -> {:error, reason, []}
    end
  end

  # A batch that lost a conflict: each record on its own, a contested one skipped.
  defp delete_one_by_one(ips, now) do
    Enum.reduce_while(ips, {:ok, []}, fn ip, {:ok, acc} ->
      case transaction_once(fn -> delete_if_reclaimable(ip, now) end) do
        {:ok, deleted} -> {:cont, {:ok, deleted ++ acc}}
        {:error, :nomore} -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, reason, acc}}
      end
    end)
  end

  # IPs of the records the match spec cannot rule out: state :expired,
  # expires_at before now, or an expires_at it cannot compare (left to
  # reclaimable?/2). A match spec tries its clauses in order and returns an
  # object once, for the first clause that matches.
  defp expired_candidates(now) do
    head = {:leases, :"$3", :_, :"$1", :"$2", :_, :_, :_, :_}

    spec = [
      {head, [{:==, :"$2", :expired}], [:"$3"]},
      {head, [ms_comparable_datetime(:"$1"), ms_expires(:<, :"$1", now)], [:"$3"]},
      {head, [{:not, ms_comparable_datetime(:"$1")}], [:"$3"]}
    ]

    {:ok, :mnesia.dirty_select(:leases, spec)}
  catch
    :exit, {:aborted, reason} -> {:error, reason}
  end

  # Only a hint, read without a lock: delete_if_reclaimable/2 decides. A record
  # it cannot judge (a failed read, or an expires_at reclaimable?/2 cannot
  # compare) goes to the locked check, whose transaction aborts on the same
  # error and halts the sweep with {:error, reason, deleted}, rather than the
  # sweep raising outside a transaction and losing the leases it deleted.
  defp dirty_reclaimable?(ip, now) do
    case :mnesia.dirty_read(:leases, ip) do
      [record] -> reclaimable?(record, now)
      [] -> false
    end
  catch
    kind, _ when kind in [:exit, :error] -> true
  end

  defp delete_if_reclaimable(ip, now) do
    case :mnesia.read(:leases, ip, :write) do
      [record] ->
        if reclaimable?(record, now) do
          :ok = :mnesia.delete({:leases, ip})
          [record_to_lease(record)]
        else
          []
        end

      [] ->
        []
    end
  end

  defp reclaimable?({:leases, _ip, _mac, _expires_at, :expired, _, _, _, _}, _now), do: true

  defp reclaimable?({:leases, _ip, _mac, expires_at, _state, _, _, _, _}, now),
    do: DateTime.compare(expires_at, now) == :lt

  # ── Match specs on expires_at ──────────────────────────────────────────────

  # Match-spec guard: the value bound to `var` is a DateTime that ms_expires/3
  # can compare: ISO calendar, in UTC. Every expires_at Shatter writes is one
  # (DateTime.utc_now/0, DateTime.add/3); records that fail it are left to
  # DateTime.compare/2.
  @doc false
  @spec ms_comparable_datetime(atom()) :: tuple()
  def ms_comparable_datetime(var) do
    {:andalso, {:is_map, var},
     {:andalso, {:==, {:map_get, :calendar, var}, Calendar.ISO},
      {:andalso, {:==, {:map_get, :utc_offset, var}, 0}, {:==, {:map_get, :std_offset, var}, 0}}}}
  end

  # Match-spec guard: the DateTime bound to `var` is after (:>) or before (:<)
  # `now`, as DateTime.compare/2 would say. A match spec cannot call
  # DateTime.compare/2, but for UTC ISO date-times (ms_comparable_datetime/1
  # must hold too) the tuple {year, month, day, hour, minute, second,
  # microsecond} orders the same way.
  @doc false
  @spec ms_expires(:> | :<, atom(), DateTime.t()) :: tuple()
  def ms_expires(op, var, %DateTime{} = now) when op in [:>, :<] do
    %DateTime{year: y, month: mo, day: d, hour: h, minute: mi, second: s, microsecond: {us, _}} =
      now |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)

    fields = for key <- [:year, :month, :day, :hour, :minute, :second], do: {:map_get, key, var}
    microsecond = {:element, 1, {:map_get, :microsecond, var}}

    # {{...}} builds a tuple in a match spec.
    {op, {List.to_tuple(fields ++ [microsecond])}, {{y, mo, d, h, mi, s, us}}}
  end

  # ── Pool API ───────────────────────────────────────────────────────────────

  @spec insert_pool(Pool.t()) :: :ok | {:error, term()}
  def insert_pool(%Pool{} = pool) do
    case txn(fn -> :mnesia.write(pool_to_record(pool)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Inserts `pool` unless it conflicts with a stored pool: its range overlaps
  another pool's, or it is `local` and a local pool exists already (there must
  be one unambiguous pool for non-relayed clients). The check and the write run
  in one transaction. `{:error, {:conflict, message}}` on a conflict.
  """
  @spec insert_new_pool(Pool.t()) :: :ok | {:error, {:conflict, String.t()}} | {:error, term()}
  def insert_new_pool(%Pool{} = pool) do
    transaction(fn ->
      existing =
        :mnesia.match_object({:pools, :_, :_, :_, :_, :_, :_, :_, :_})
        |> Enum.map(&record_to_pool/1)

      case pool_conflict(existing, pool) do
        nil -> :mnesia.write(pool_to_record(pool))
        message -> :mnesia.abort({:conflict, message})
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp pool_conflict(existing, pool) do
    overlapping = Enum.find(existing, &ranges_overlap?(&1, pool))
    local = pool.local && Enum.find(existing, & &1.local)

    cond do
      overlapping -> "range overlaps pool #{overlapping.id}"
      local -> "a local pool already exists: #{local.id}"
      true -> nil
    end
  end

  defp ranges_overlap?(%Pool{} = a, %Pool{} = b) do
    ip_to_int(a.range_start) <= ip_to_int(b.range_end) and
      ip_to_int(b.range_start) <= ip_to_int(a.range_end)
  end

  @spec get_pool(term()) :: {:ok, Pool.t()} | {:error, :not_found} | {:error, term()}
  def get_pool(id) do
    case txn(fn -> :mnesia.read(:pools, id) end) do
      {:ok, [record]} -> {:ok, record_to_pool(record)}
      {:ok, []} -> {:error, :not_found}
      err -> err
    end
  end

  # After the delete commits, the pool's next-fit cursors are dropped on every
  # node (Shatter.Allocator.forget_pool/1).
  @spec delete_pool(term()) :: :ok | {:error, term()}
  def delete_pool(id) do
    case txn(fn -> :mnesia.delete(:pools, id, :write) end) do
      {:ok, :ok} -> Shatter.Allocator.forget_pool(id)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list_pools() :: {:ok, [Pool.t()]} | {:error, term()}
  def list_pools do
    case txn(fn -> :mnesia.match_object({:pools, :_, :_, :_, :_, :_, :_, :_, :_}) end) do
      {:ok, records} -> {:ok, Enum.map(records, &record_to_pool/1)}
      err -> err
    end
  end

  @spec find_pool_for_giaddr(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  def find_pool_for_giaddr({0, 0, 0, 0}) do
    case txn(fn -> :mnesia.match_object({:pools, :_, :_, :_, :_, :_, :_, :_, true}) end) do
      {:ok, []} ->
        {:error, :no_pool}

      {:ok, records} ->
        pool = records |> Enum.map(&record_to_pool/1) |> Enum.min_by(& &1.id)
        {:ok, pool}

      err ->
        err
    end
  end

  def find_pool_for_giaddr(giaddr) do
    case list_pools() do
      {:ok, pools} ->
        case Enum.filter(pools, &(not &1.local and same_subnet?(&1, giaddr))) do
          [] -> {:error, :no_pool}
          matches -> {:ok, Enum.min_by(matches, & &1.id)}
        end

      err ->
        err
    end
  end

  @doc """
  The pool whose range contains `ip` (lowest id if ranges overlap). Used for a
  client that already has an address: a RENEWING client unicasts straight to
  the server with giaddr 0 even when it lives behind a relay.
  """
  @spec find_pool_for_ip(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  def find_pool_for_ip(ip) do
    case list_pools() do
      {:ok, pools} ->
        case Enum.filter(pools, &Pool.contains?(&1, ip)) do
          [] -> {:error, :no_pool}
          matches -> {:ok, Enum.min_by(matches, & &1.id)}
        end

      err ->
        err
    end
  end

  # ── Status ─────────────────────────────────────────────────────────────────

  @tables [:leases, :pools]

  @type mnesia_status :: :running | :stopped | :no_majority
  @type table_info :: %{majority: boolean(), all_nodes: [node()], active_replicas: [node()]}
  @type pool_usage :: %{
          id: term(),
          size: pos_integer(),
          active: non_neg_integer(),
          declined: non_neg_integer(),
          utilization: float()
        }
  @type status :: %{
          mnesia_status: mnesia_status(),
          lease_count: non_neg_integer() | nil,
          pool_count: non_neg_integer() | nil,
          leases_by_node: %{optional(node() | nil) => pos_integer()} | nil,
          pools: [pool_usage()] | nil
        }

  @doc """
  A snapshot of this node's storage:

    * `lease_count` — the leases active at `now` (see `Shatter.Lease.active?/2`).
    * `pool_count` — the pools.
    * `leases_by_node` — the active leases per `granted_by_node` (`nil` for a
      lease without one); nodes with no active lease are left out. Read from
      the replicated table, so a node that has left the cluster still appears
      while its leases are active.
    * `pools` — per pool, sorted by id: its `size`, the `active` leases in its
      range, the `declined` addresses still held (`expires_at` after `now`) and
      `utilization`, `(active + declined) / size` rounded to 4 decimals: the
      share of the pool that cannot be offered now. An address inside two
      overlapping ranges counts toward both.

  `lease_count`, `leases_by_node` and `pools` come from one dirty scan of
  `:leases` with the same `now`, so they agree with each other, and the scan
  takes no lock that would hold up allocation: this is a monitoring view, not
  a decision.

  Never raises or exits. A field that cannot be read (Mnesia stopped, the
  read aborted) is `nil`. A count transaction that aborts with `:no_majority`
  turns the status into `:no_majority`.
  """
  @spec status(DateTime.t()) :: status()
  def status(now \\ DateTime.utc_now()) do
    case mnesia_status() do
      :stopped ->
        %{
          mnesia_status: :stopped,
          lease_count: nil,
          pool_count: nil,
          leases_by_node: nil,
          pools: nil
        }

      status ->
        leases = scan_leases(now)
        pool_count = count_pools()

        status = if match?({:error, :no_majority}, pool_count), do: :no_majority, else: status

        %{
          mnesia_status: status,
          lease_count: with({:ok, l} <- leases, do: {:ok, l.count}) |> ok_or_nil(),
          pool_count: ok_or_nil(pool_count),
          leases_by_node: with({:ok, l} <- leases, do: {:ok, l.by_node}) |> ok_or_nil(),
          pools: pool_usage(leases) |> ok_or_nil()
        }
    end
  end

  # One dirty pass over the leases that can hold an address. `:expired`
  # records never do, so the match spec skips them; the expiry check needs
  # DateTime.compare/2, which a match spec cannot do. Active goes through
  # Lease.active?/2 so its definition lives in one place.
  defp scan_leases(now) do
    spec =
      for state <- [:offered, :bound, :declined] do
        {{:leases, :"$1", :_, :"$2", state, :_, :_, :_, :"$3"}, [],
         [{{:"$1", :"$2", state, :"$3"}}]}
      end

    safe_dirty(fn ->
      {count, by_node, active, declined} =
        :mnesia.dirty_select(:leases, spec)
        |> Enum.reduce({0, %{}, [], []}, fn {ip, expires_at, state, node},
                                            {count, by_node, active, declined} = acc ->
          cond do
            Lease.active?(%Lease{ip: ip, mac: nil, expires_at: expires_at, state: state}, now) ->
              {count + 1, Map.update(by_node, node, 1, &(&1 + 1)), [ip_to_int(ip) | active],
               declined}

            state == :declined and DateTime.compare(expires_at, now) == :gt ->
              {count, by_node, active, [ip_to_int(ip) | declined]}

            true ->
              acc
          end
        end)

      %{
        count: count,
        by_node: by_node,
        active: sorted_tuple(active),
        declined: sorted_tuple(declined)
      }
    end)
  end

  defp pool_usage({:error, _} = err), do: err

  defp pool_usage({:ok, leases}) do
    safe_dirty(fn ->
      :mnesia.dirty_match_object({:pools, :_, :_, :_, :_, :_, :_, :_, :_})
      |> Enum.map(&record_to_pool/1)
      |> Enum.sort_by(& &1.id)
      |> Enum.map(fn %Pool{range_start: first, range_end: last} = pool ->
        size = Pool.size(pool)
        active = count_between(leases.active, ip_to_int(first), ip_to_int(last))
        declined = count_between(leases.declined, ip_to_int(first), ip_to_int(last))

        %{
          id: pool.id,
          size: size,
          active: active,
          declined: declined,
          utilization: Float.round((active + declined) / size, 4)
        }
      end)
    end)
  end

  defp sorted_tuple(ints), do: ints |> Enum.sort() |> List.to_tuple()

  # The number of elements of the sorted tuple in `lo..hi`.
  defp count_between(sorted, lo, hi), do: lower_bound(sorted, hi + 1) - lower_bound(sorted, lo)

  # The index of the first element `>= x` (tuple_size when there is none).
  defp lower_bound(sorted, x), do: lower_bound(sorted, x, 0, tuple_size(sorted))
  defp lower_bound(_sorted, _x, lo, hi) when lo >= hi, do: lo

  defp lower_bound(sorted, x, lo, hi) do
    mid = div(lo + hi, 2)

    if elem(sorted, mid) < x,
      do: lower_bound(sorted, x, mid + 1, hi),
      else: lower_bound(sorted, x, lo, mid)
  end

  @doc """
  The Mnesia status of this node, read from `:mnesia.system_info/1` and the
  majority settings of the Shatter tables. See `mnesia_status/2`.
  """
  @spec mnesia_status() :: mnesia_status()
  def mnesia_status do
    running = safe(fn -> :mnesia.system_info(:is_running) end, :no)
    infos = if running == :yes, do: Enum.flat_map(@tables, &table_info/1), else: []
    mnesia_status(running, infos)
  end

  @doc """
  Decides the Mnesia status from `:mnesia.system_info(:is_running)` and the
  info of each Shatter table.

  Anything other than `:yes` is `:stopped`. A running node has `:no_majority`
  when any table with `majority: true` does not have a strict majority of its
  replicas (`all_nodes`) among its `active_replicas`. Tables without majority
  never lose it: Mnesia lets any replica write to them.
  """
  @spec mnesia_status(atom(), [table_info()]) :: mnesia_status()
  def mnesia_status(:yes, table_infos) do
    if Enum.all?(table_infos, &has_majority?/1), do: :running, else: :no_majority
  end

  def mnesia_status(_is_running, _table_infos), do: :stopped

  defp has_majority?(%{majority: false}), do: true

  defp has_majority?(%{majority: true, all_nodes: all, active_replicas: active}) do
    all = Enum.uniq(all)
    Enum.count(all, &(&1 in active)) * 2 > length(all)
  end

  # A table that does not exist (yet) has no majority setting to violate.
  defp table_info(table) do
    safe(
      fn ->
        [
          %{
            majority: :mnesia.table_info(table, :majority),
            all_nodes: :mnesia.table_info(table, :all_nodes),
            active_replicas: :mnesia.table_info(table, :active_replicas)
          }
        ]
      end,
      []
    )
  end

  @doc "Counts the leases that are active at `now` (see `Shatter.Lease.active?/2`)."
  @spec count_active_leases(DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count_active_leases(%DateTime{} = now) do
    # The match spec skips `:expired` records (never active); the rest go
    # through Lease.active?/2 so the definition of "active" lives in one place.
    # The expiry check needs DateTime.compare/2, which a match spec cannot do.
    spec =
      for state <- [:offered, :bound] do
        {{:leases, :_, :_, :_, state, :_, :_, :_, :_}, [], [:"$_"]}
      end

    safe_txn(fn ->
      :mnesia.select(:leases, spec)
      |> Enum.count(&Lease.active?(record_to_lease(&1), now))
    end)
  end

  @doc "Counts the pools."
  @spec count_pools() :: {:ok, non_neg_integer()} | {:error, term()}
  def count_pools, do: safe_txn(fn -> length(:mnesia.all_keys(:pools)) end)

  defp ok_or_nil({:ok, value}), do: value
  defp ok_or_nil({:error, _}), do: nil

  defp safe_txn(fun), do: safe(fn -> txn(fun) end, {:error, :mnesia_unavailable})

  # Dirty operations exit with `{:aborted, reason}` when they cannot read.
  defp safe_dirty(fun), do: safe(fn -> {:ok, fun.()} end, {:error, :mnesia_unavailable})

  defp safe(fun, fallback) do
    fun.()
  catch
    :exit, _ -> fallback
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp txn(fun), do: transaction(fun)

  defp lease_to_record(%Lease{} = l) do
    {:leases, l.ip, l.mac, l.expires_at, l.state, l.hostname, l.client_id, l.requested_options,
     l.granted_by_node}
  end

  defp record_to_lease(
         {:leases, ip, mac, expires_at, state, hostname, client_id, requested_options,
          granted_by_node}
       ) do
    %Lease{
      ip: ip,
      mac: mac,
      expires_at: expires_at,
      state: state,
      hostname: hostname,
      client_id: client_id,
      requested_options: requested_options,
      granted_by_node: granted_by_node
    }
  end

  defp pool_to_record(%Pool{} = p) do
    {:pools, p.id, p.range_start, p.range_end, p.subnet_mask, p.gateway, p.dns_servers,
     p.lease_duration_seconds, p.local}
  end

  defp record_to_pool(
         {:pools, id, range_start, range_end, subnet_mask, gateway, dns_servers,
          lease_duration_seconds, local}
       ) do
    %Pool{
      id: id,
      range_start: range_start,
      range_end: range_end,
      subnet_mask: subnet_mask,
      gateway: gateway,
      dns_servers: dns_servers,
      lease_duration_seconds: lease_duration_seconds,
      local: local
    }
  end

  defp record_to_pool(
         {:pools, id, range_start, range_end, subnet_mask, gateway, dns_servers,
          lease_duration_seconds}
       ) do
    %Pool{
      id: id,
      range_start: range_start,
      range_end: range_end,
      subnet_mask: subnet_mask,
      gateway: gateway,
      dns_servers: dns_servers,
      lease_duration_seconds: lease_duration_seconds,
      local: false
    }
  end

  defp same_subnet?(%Pool{range_start: start, subnet_mask: mask}, ip) do
    (ip_to_int(ip) &&& ip_to_int(mask)) == (ip_to_int(start) &&& ip_to_int(mask))
  end

  defp ip_to_int({a, b, c, d}), do: a * 16_777_216 + b * 65_536 + c * 256 + d
end
