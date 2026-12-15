defmodule Shatter.Store.Status do
  @moduledoc false
  # Monitoring views of this node's storage: the status snapshot, the Mnesia
  # status and counts. Called through Shatter.Store, which documents the
  # public functions and types.

  import Shatter.Store.Records, only: [lease_record: 1, pool_record: 1]

  alias Shatter.{IP, Lease, Pool, Store}
  alias Shatter.Store.{Mnesia, Records}

  import Mnesia, only: [safe: 2]

  @spec status(DateTime.t()) :: Store.status()
  def status(now) do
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
        {lease_record(ip: :"$1", expires_at: :"$2", state: state, granted_by_node: :"$3", _: :_),
         [], [{{:"$1", :"$2", state, :"$3"}}]}
      end

    safe_dirty(fn ->
      {count, by_node, active, declined} =
        :mnesia.dirty_select(:leases, spec)
        |> Enum.reduce({0, %{}, [], []}, &tally(&1, &2, now))

      %{
        count: count,
        by_node: by_node,
        active: sorted_tuple(active),
        declined: sorted_tuple(declined)
      }
    end)
  end

  defp tally({ip, expires_at, state, node}, {count, by_node, active, declined} = acc, now) do
    cond do
      Lease.active?(%Lease{ip: ip, mac: nil, expires_at: expires_at, state: state}, now) ->
        {count + 1, Map.update(by_node, node, 1, &(&1 + 1)), [IP.to_int(ip) | active], declined}

      state == :declined and DateTime.compare(expires_at, now) == :gt ->
        {count, by_node, active, [IP.to_int(ip) | declined]}

      true ->
        acc
    end
  end

  defp pool_usage({:error, _} = err), do: err

  defp pool_usage({:ok, leases}) do
    safe_dirty(fn ->
      :mnesia.dirty_match_object(pool_record(_: :_))
      |> Enum.map(&Records.to_pool/1)
      |> Enum.sort_by(& &1.id)
      |> Enum.map(&usage(&1, leases))
    end)
  end

  defp usage(%Pool{range_start: first, range_end: last} = pool, leases) do
    size = Pool.size(pool)
    active = count_between(leases.active, IP.to_int(first), IP.to_int(last))
    declined = count_between(leases.declined, IP.to_int(first), IP.to_int(last))

    %{
      id: pool.id,
      size: size,
      active: active,
      declined: declined,
      utilization: Float.round((active + declined) / size, 4)
    }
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

  @spec mnesia_status() :: Store.mnesia_status()
  def mnesia_status do
    running = safe(fn -> :mnesia.system_info(:is_running) end, :no)
    infos = if running == :yes, do: Enum.flat_map(Mnesia.tables(), &table_info/1), else: []
    mnesia_status(running, infos)
  end

  @spec mnesia_status(atom(), [Store.table_info()]) :: Store.mnesia_status()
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

  @spec count_active_leases(DateTime.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def count_active_leases(%DateTime{} = now) do
    # The match spec skips `:expired` records (never active); the rest go
    # through Lease.active?/2 so the definition of "active" lives in one place.
    # The expiry check needs DateTime.compare/2, which a match spec cannot do.
    spec =
      for state <- [:offered, :bound] do
        {lease_record(state: state, _: :_), [], [:"$_"]}
      end

    safe_txn(fn ->
      :mnesia.select(:leases, spec)
      |> Enum.count(&Lease.active?(Records.to_lease(&1), now))
    end)
  end

  @spec count_pools() :: {:ok, non_neg_integer()} | {:error, term()}
  def count_pools, do: safe_txn(fn -> length(:mnesia.all_keys(:pools)) end)

  defp ok_or_nil({:ok, value}), do: value
  defp ok_or_nil({:error, _}), do: nil

  defp safe_txn(fun), do: safe(fn -> Mnesia.transaction(fun) end, {:error, :mnesia_unavailable})

  # Dirty operations exit with `{:aborted, reason}` when they cannot read.
  defp safe_dirty(fun), do: safe(fn -> {:ok, fun.()} end, {:error, :mnesia_unavailable})
end
