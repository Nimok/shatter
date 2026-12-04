defmodule Shatter.Store do
  @moduledoc false

  use GenServer

  require Logger

  import Bitwise, only: [&&&: 2]

  alias Shatter.{Lease, Pool}

  # ── Lifecycle ──────────────────────────────────────────────────────────────

  def start_link(opts), do: GenServer.start_link(__MODULE__, :ok, opts)

  @impl true
  def init(:ok) do
    configured = Application.get_env(:shatter, __MODULE__, []) |> Keyword.get(:table_type, :disc_copies)
    table_type = if configured != :ram_copies and node() == :nonode@nohost, do: :ram_copies, else: configured
    :ok = ensure_schema(table_type)
    :ok = ensure_tables(table_type)
    {:ok, %{}}
  end

  defp ensure_schema(:ram_copies), do: :ok

  defp ensure_schema(_) do
    case :mnesia.create_schema([node()]) do
      :ok -> :ok
      {:error, {_, {:already_exists, _}}} -> :ok
    end
  end

  defp ensure_tables(table_type) do
    create_table(:leases, [
      {:attributes, [:ip, :mac, :expires_at, :state, :hostname, :client_id, :requested_options, :granted_by_node]},
      {:index, [:mac]},
      {table_type, [node()]}
    ])

    create_table(:pools, [
      {:attributes, [:id, :range_start, :range_end, :subnet_mask, :gateway, :dns_servers, :lease_duration_seconds, :local]},
      {table_type, [node()]}
    ])

    case :mnesia.wait_for_tables([:leases, :pools], 5_000) do
      :ok -> :ok
      {:timeout, tables} -> raise "Mnesia tables timed out waiting: #{inspect(tables)}"
      {:error, reason} -> raise "Mnesia wait_for_tables failed: #{inspect(reason)}"
    end
  end

  defp create_table(name, opts) do
    case :mnesia.create_table(name, opts) do
      {:atomic, :ok} -> :ok
      {:aborted, {:already_exists, ^name}} -> migrate_table(name, opts)
      {:aborted, reason} -> raise "failed to create Mnesia table #{inspect(name)}: #{inspect(reason)}"
    end
  end

  @old_pool_attrs [:id, :range_start, :range_end, :subnet_mask, :gateway, :dns_servers, :lease_duration_seconds]
  @new_pool_attrs [:id, :range_start, :range_end, :subnet_mask, :gateway, :dns_servers, :lease_duration_seconds, :local]

  defp migrate_table(:pools, _opts) do
    case :mnesia.table_info(:pools, :attributes) do
      @old_pool_attrs ->
        case :mnesia.transform_table(
               :pools,
               fn {_, id, rs, re, sm, gw, dns, dur} -> {:pools, id, rs, re, sm, gw, dns, dur, true} end,
               @new_pool_attrs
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
  node cannot reach a majority of), it logs a warning and emits
  `[:shatter, :partition, :quorum_lost]` before returning the error.
  """
  @spec transaction((-> result)) :: {:ok, result} | {:error, term()} when result: term()
  def transaction(fun) do
    case :mnesia.transaction(fun) do
      {:atomic, result} ->
        {:ok, result}

      {:aborted, {:no_majority, table} = reason} ->
        Logger.warning("Mnesia: quorum lost, no majority for table #{inspect(table)}; transaction aborted")
        Shatter.Telemetry.quorum_lost()
        {:error, reason}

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

  @spec get_lease_by_ip(:inet.ip4_address()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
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
      {:ok, []} -> {:error, :not_found}
      {:ok, [record]} -> {:ok, record_to_lease(record)}
      {:ok, records} -> {:ok, records |> Enum.map(&record_to_lease/1) |> Enum.max_by(& &1.expires_at, DateTime)}
      err -> err
    end
  end

  @doc """
  Deletes, in one transaction, every lease that is reclaimable at `now`: its
  `expires_at` is before `now`, or its state is `:expired`. Returns the deleted
  leases.

  The condition is evaluated on the records read inside the transaction (under
  a table write lock), and each record is removed with `delete_object/3`, so a
  newer lease written to the same IP is never deleted. Concurrent callers (for
  example the reapers on several nodes) serialize on the lock; whoever comes
  second finds nothing left to delete.
  """
  @spec delete_expired(DateTime.t()) :: {:ok, [Lease.t()]} | {:error, term()}
  def delete_expired(%DateTime{} = now) do
    txn(fn ->
      :mnesia.select(:leases, [{{:leases, :_, :_, :_, :_, :_, :_, :_, :_}, [], [:"$_"]}], :write)
      |> Enum.filter(&reclaimable?(&1, now))
      |> Enum.map(fn record ->
        :ok = :mnesia.delete_object(:leases, record, :write)
        record_to_lease(record)
      end)
    end)
  end

  defp reclaimable?({:leases, _ip, _mac, _expires_at, :expired, _, _, _, _}, _now), do: true
  defp reclaimable?({:leases, _ip, _mac, expires_at, _state, _, _, _, _}, now), do: DateTime.compare(expires_at, now) == :lt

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
      existing = :mnesia.match_object({:pools, :_, :_, :_, :_, :_, :_, :_, :_}) |> Enum.map(&record_to_pool/1)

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
    ip_to_int(a.range_start) <= ip_to_int(b.range_end) and ip_to_int(b.range_start) <= ip_to_int(a.range_end)
  end

  @spec get_pool(term()) :: {:ok, Pool.t()} | {:error, :not_found} | {:error, term()}
  def get_pool(id) do
    case txn(fn -> :mnesia.read(:pools, id) end) do
      {:ok, [record]} -> {:ok, record_to_pool(record)}
      {:ok, []} -> {:error, :not_found}
      err -> err
    end
  end

  @spec delete_pool(term()) :: :ok | {:error, term()}
  def delete_pool(id) do
    case txn(fn -> :mnesia.delete(:pools, id, :write) end) do
      {:ok, :ok} -> :ok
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
  @type status :: %{
          mnesia_status: mnesia_status(),
          lease_count: non_neg_integer() | nil,
          pool_count: non_neg_integer() | nil
        }

  @doc """
  A snapshot of this node's storage: the Mnesia status, the number of active
  leases (see `Shatter.Lease.active?/2`) and the number of pools.

  Never raises or exits. A count that cannot be read (Mnesia stopped, the
  transaction aborted) is `nil`. A count transaction that aborts with
  `:no_majority` turns the status into `:no_majority`.
  """
  @spec status(DateTime.t()) :: status()
  def status(now \\ DateTime.utc_now()) do
    case mnesia_status() do
      :stopped ->
        %{mnesia_status: :stopped, lease_count: nil, pool_count: nil}

      status ->
        lease_count = count_active_leases(now)
        pool_count = count_pools()

        status =
          if Enum.any?([lease_count, pool_count], &match?({:error, {:no_majority, _}}, &1)),
            do: :no_majority,
            else: status

        %{mnesia_status: status, lease_count: ok_or_nil(lease_count), pool_count: ok_or_nil(pool_count)}
    end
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

  defp safe(fun, fallback) do
    fun.()
  catch
    :exit, _ -> fallback
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp txn(fun), do: transaction(fun)

  defp lease_to_record(%Lease{} = l) do
    {:leases, l.ip, l.mac, l.expires_at, l.state, l.hostname, l.client_id, l.requested_options, l.granted_by_node}
  end

  defp record_to_lease({:leases, ip, mac, expires_at, state, hostname, client_id, requested_options, granted_by_node}) do
    %Lease{ip: ip, mac: mac, expires_at: expires_at, state: state, hostname: hostname, client_id: client_id, requested_options: requested_options, granted_by_node: granted_by_node}
  end

  defp pool_to_record(%Pool{} = p) do
    {:pools, p.id, p.range_start, p.range_end, p.subnet_mask, p.gateway, p.dns_servers, p.lease_duration_seconds, p.local}
  end

  defp record_to_pool({:pools, id, range_start, range_end, subnet_mask, gateway, dns_servers, lease_duration_seconds, local}) do
    %Pool{id: id, range_start: range_start, range_end: range_end, subnet_mask: subnet_mask, gateway: gateway, dns_servers: dns_servers, lease_duration_seconds: lease_duration_seconds, local: local}
  end

  defp record_to_pool({:pools, id, range_start, range_end, subnet_mask, gateway, dns_servers, lease_duration_seconds}) do
    %Pool{id: id, range_start: range_start, range_end: range_end, subnet_mask: subnet_mask, gateway: gateway, dns_servers: dns_servers, lease_duration_seconds: lease_duration_seconds, local: false}
  end

  defp same_subnet?(%Pool{range_start: start, subnet_mask: mask}, ip) do
    (ip_to_int(ip) &&& ip_to_int(mask)) == (ip_to_int(start) &&& ip_to_int(mask))
  end

  defp ip_to_int({a, b, c, d}), do: a * 16_777_216 + b * 65_536 + c * 256 + d
end
