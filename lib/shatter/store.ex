defmodule Shatter.Store do
  @moduledoc """
  The Mnesia layer: every read and write of the `:leases` and `:pools` tables
  goes through here (or, for allocation decisions, through
  `Shatter.Allocator`, which uses `transaction/1`).

  This module is the interface; the work is done in:

    * `Shatter.Store.Schema` — getting the tables loaded on this node:
      cluster formation, local tables on an unnamed node, migration, majority;
    * `Shatter.Store.Leases` and `Shatter.Store.Pools` — the two tables;
    * `Shatter.Store.Status` — monitoring views and counts;
    * `Shatter.Store.Mnesia` — the transaction wrapper and table names;
    * `Shatter.Store.Records` — the record layout.

  The process started by `start_link/1` sets the tables up in `init/1`, so
  the children started after it in the supervision tree find them loaded, and
  then reacts to peers connecting (`peer_up/1`). Peers ask for
  `local_state/0` over `:erpc` by this module's name.
  """

  use GenServer

  alias Shatter.{Lease, Pool}
  alias Shatter.Store.{Leases, Mnesia, Pools, Schema, Status}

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

  # ── Lifecycle ──────────────────────────────────────────────────────────────

  def start_link(opts), do: GenServer.start_link(__MODULE__, :ok, opts)

  @impl true
  def init(:ok) do
    :ok = Schema.setup(config())
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:peer_up, peer}, state) do
    Schema.peer_up(peer)
    {:noreply, state}
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  defp config, do: Application.get_env(:shatter, __MODULE__, [])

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
  defdelegate local_state, to: Schema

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
  def await_tables(config \\ config()), do: Schema.await_tables(config)

  # ── Transactions ───────────────────────────────────────────────────────────

  @doc """
  Runs `fun` in a Mnesia transaction: `{:ok, result}` or `{:error, reason}`.

  Every transaction in Shatter goes through this function (or its variant
  that never restarts, used by the lease sweep), so quorum loss is detected in
  one place: when Mnesia aborts with `{:no_majority, table}` (a table with
  `majority` set whose replicas this node cannot reach a majority of), it logs
  a warning, emits `[:shatter, :partition, :quorum_lost]` and returns
  `{:error, :no_majority}`.

  Mnesia checks majority when a transaction takes a write lock, so reads still
  succeed on a node in a minority partition; any write is refused.
  """
  @spec transaction((-> result)) :: {:ok, result} | {:error, :no_majority} | {:error, term()}
        when result: term()
  defdelegate transaction(fun), to: Mnesia

  # ── Leases ─────────────────────────────────────────────────────────────────

  @spec insert_lease(Lease.t()) :: :ok | {:error, term()}
  defdelegate insert_lease(lease), to: Leases, as: :insert

  @spec update_lease(Lease.t()) :: :ok | {:error, term()}
  defdelegate update_lease(lease), to: Leases, as: :insert

  @spec get_lease_by_ip(:inet.ip4_address()) ::
          {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  defdelegate get_lease_by_ip(ip), to: Leases, as: :get_by_ip

  @doc "The client's lease; the one that expires last if it has several."
  @spec get_lease_by_mac(binary()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  defdelegate get_lease_by_mac(mac), to: Leases, as: :get_by_mac

  @spec delete_lease(:inet.ip4_address()) :: :ok | {:error, term()}
  defdelegate delete_lease(ip), to: Leases, as: :delete

  @spec list_leases() :: {:ok, [Lease.t()]} | {:error, term()}
  defdelegate list_leases, to: Leases, as: :list

  @doc """
  Deletes every lease that is reclaimable at `now`: its `expires_at` is before
  `now`, or its state is `:expired`. Returns the deleted leases.

  It takes no table lock. A dirty `select` with a match spec finds the
  candidates in the local replica without copying the rest of the table. They
  are then deleted in transactions of up to 100 records, each read again under
  its record write lock and deleted only if it is still reclaimable: a lease
  renewed or re-offered since the select is kept. Concurrent callers (for
  example the reapers on several nodes) may pick the same candidates; whoever
  comes second finds them gone.

  The sweep gives way to allocations. Its transactions are never restarted: a
  batch that loses a lock conflict to an allocation is retried once record by
  record, and a record still contested is skipped and left to the next sweep
  (an allocation reusing a lapsed record is about to overwrite it anyway).
  Restarting instead lets the sweep and the allocations that reuse lapsed
  records restart each other over and over, with Mnesia's backoff growing on
  every retry. Candidates are also checked with a dirty read just before their
  batch, so records reused since the select are not locked at all.

  `{:error, reason, deleted}` when a transaction aborts for any other reason
  (e.g. `:no_majority`): `deleted` are the leases the batches committed before
  it deleted, which stay deleted.
  """
  @spec delete_expired(DateTime.t()) :: {:ok, [Lease.t()]} | {:error, term(), [Lease.t()]}
  defdelegate delete_expired(now), to: Leases

  @doc false
  defdelegate delete_reclaimable(ips, now), to: Leases

  @doc false
  defdelegate ms_comparable_datetime(var), to: Leases

  @doc false
  defdelegate ms_expires(op, var, now), to: Leases

  # ── Pools ──────────────────────────────────────────────────────────────────

  @spec insert_pool(Pool.t()) :: :ok | {:error, term()}
  defdelegate insert_pool(pool), to: Pools, as: :insert

  @doc """
  Inserts `pool` unless it conflicts with a stored pool: its range overlaps
  another pool's, or it is `local` and a local pool exists already (there must
  be one unambiguous pool for non-relayed clients). The check and the write run
  in one transaction. `{:error, {:conflict, message}}` on a conflict.
  """
  @spec insert_new_pool(Pool.t()) :: :ok | {:error, {:conflict, String.t()}} | {:error, term()}
  defdelegate insert_new_pool(pool), to: Pools, as: :insert_new

  @spec get_pool(term()) :: {:ok, Pool.t()} | {:error, :not_found} | {:error, term()}
  defdelegate get_pool(id), to: Pools, as: :get

  @doc """
  Deletes the pool. After the delete commits, the pool's next-fit cursors are
  dropped on every node (`Shatter.Allocator.forget_pool/1`).
  """
  @spec delete_pool(term()) :: :ok | {:error, term()}
  defdelegate delete_pool(id), to: Pools, as: :delete

  @spec list_pools() :: {:ok, [Pool.t()]} | {:error, term()}
  defdelegate list_pools, to: Pools, as: :list

  @doc """
  The pool for a client that has no address yet. giaddr `0.0.0.0` (no relay)
  means the local pool; a relay's giaddr means the non-local pool on its
  subnet. Lowest id if several match.
  """
  @spec find_pool_for_giaddr(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  defdelegate find_pool_for_giaddr(giaddr), to: Pools, as: :find_for_giaddr

  @doc """
  The pool whose range contains `ip` (lowest id if ranges overlap). Used for a
  client that already has an address: a RENEWING client unicasts straight to
  the server with giaddr 0 even when it lives behind a relay.
  """
  @spec find_pool_for_ip(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  defdelegate find_pool_for_ip(ip), to: Pools, as: :find_for_ip

  # ── Status ─────────────────────────────────────────────────────────────────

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
  def status(now \\ DateTime.utc_now()), do: Status.status(now)

  @doc """
  The Mnesia status of this node, read from `:mnesia.system_info/1` and the
  majority settings of the Shatter tables. See `mnesia_status/2`.
  """
  @spec mnesia_status() :: mnesia_status()
  defdelegate mnesia_status, to: Status

  @doc """
  Decides the Mnesia status from `:mnesia.system_info(:is_running)` and the
  info of each Shatter table.

  Anything other than `:yes` is `:stopped`. A running node has `:no_majority`
  when any table with `majority: true` does not have a strict majority of its
  replicas (`all_nodes`) among its `active_replicas`. Tables without majority
  never lose it: Mnesia lets any replica write to them.
  """
  @spec mnesia_status(atom(), [table_info()]) :: mnesia_status()
  defdelegate mnesia_status(is_running, table_infos), to: Status

  @doc "Counts the leases that are active at `now` (see `Shatter.Lease.active?/2`)."
  @spec count_active_leases(DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate count_active_leases(now), to: Status

  @doc "Counts the pools."
  @spec count_pools() :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate count_pools, to: Status
end
