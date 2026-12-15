defmodule Shatter.Store.Leases do
  @moduledoc false
  # The :leases table: reads and writes of single leases, and the sweep that
  # deletes reclaimable ones. Called through Shatter.Store, which documents
  # the public functions.

  import Shatter.Store.Records, only: [lease_record: 1]

  alias Shatter.Lease
  alias Shatter.Store.{Mnesia, Records}

  @spec insert(Lease.t()) :: :ok | {:error, term()}
  def insert(%Lease{} = lease) do
    case Mnesia.transaction(fn -> :mnesia.write(Records.from_lease(lease)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec get_by_ip(:inet.ip4_address()) ::
          {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def get_by_ip(ip) do
    case Mnesia.transaction(fn -> :mnesia.read(:leases, ip) end) do
      {:ok, [record]} -> {:ok, Records.to_lease(record)}
      {:ok, []} -> {:error, :not_found}
      err -> err
    end
  end

  @spec delete(:inet.ip4_address()) :: :ok | {:error, term()}
  def delete(ip) do
    case Mnesia.transaction(fn -> :mnesia.delete(:leases, ip, :write) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list() :: {:ok, [Lease.t()]} | {:error, term()}
  def list do
    case Mnesia.transaction(fn -> :mnesia.match_object(lease_record(_: :_)) end) do
      {:ok, records} -> {:ok, Enum.map(records, &Records.to_lease/1)}
      err -> err
    end
  end

  @spec get_by_mac(binary()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def get_by_mac(mac) do
    case Mnesia.transaction(fn -> :mnesia.index_read(:leases, mac, :mac) end) do
      {:ok, []} -> {:error, :not_found}
      {:ok, records} -> {:ok, newest(records)}
      err -> err
    end
  end

  defp newest(records),
    do: records |> Enum.map(&Records.to_lease/1) |> Enum.max_by(& &1.expires_at, DateTime)

  # ── Sweep ──────────────────────────────────────────────────────────────────

  # Records per transaction in delete_expired/1.
  @sweep_batch 100

  @spec delete_expired(DateTime.t()) :: {:ok, [Lease.t()]} | {:error, term(), [Lease.t()]}
  def delete_expired(%DateTime{} = now) do
    case expired_candidates(now) do
      {:ok, ips} ->
        ips
        |> Enum.chunk_every(@sweep_batch)
        |> Enum.reduce_while({:ok, []}, &delete_batch(&1, &2, now))

      {:error, reason} ->
        {:error, reason, []}
    end
  end

  defp delete_batch(ips, {:ok, acc}, now) do
    case ips |> Enum.filter(&dirty_reclaimable?(&1, now)) |> delete_reclaimable(now) do
      {:ok, deleted} -> {:cont, {:ok, deleted ++ acc}}
      {:error, reason, deleted} -> {:halt, {:error, reason, deleted ++ acc}}
    end
  end

  # The locked half of delete_expired/1, for one batch of candidate IPs (in
  # tests, a stale list of candidates). Each record is read again under its
  # write lock and deleted only if it is still reclaimable at `now`.
  @spec delete_reclaimable([:inet.ip4_address()], DateTime.t()) ::
          {:ok, [Lease.t()]} | {:error, term(), [Lease.t()]}
  def delete_reclaimable([], _now), do: {:ok, []}

  def delete_reclaimable(ips, now) do
    case Mnesia.transaction_once(fn -> Enum.flat_map(ips, &delete_if_reclaimable(&1, now)) end) do
      {:ok, deleted} -> {:ok, deleted}
      {:error, :nomore} -> delete_one_by_one(ips, now)
      {:error, reason} -> {:error, reason, []}
    end
  end

  # A batch that lost a conflict: each record on its own, a contested one skipped.
  defp delete_one_by_one(ips, now) do
    Enum.reduce_while(ips, {:ok, []}, &delete_one(&1, &2, now))
  end

  defp delete_one(ip, {:ok, acc}, now) do
    case Mnesia.transaction_once(fn -> delete_if_reclaimable(ip, now) end) do
      {:ok, deleted} -> {:cont, {:ok, deleted ++ acc}}
      {:error, :nomore} -> {:cont, {:ok, acc}}
      {:error, reason} -> {:halt, {:error, reason, acc}}
    end
  end

  # IPs of the records the match spec cannot rule out: state :expired,
  # expires_at before now, or an expires_at it cannot compare (left to
  # reclaimable?/2). A match spec tries its clauses in order and returns an
  # object once, for the first clause that matches.
  defp expired_candidates(now) do
    head = lease_record(ip: :"$3", expires_at: :"$1", state: :"$2", _: :_)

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
    with [record] <- :mnesia.read(:leases, ip, :write),
         true <- reclaimable?(record, now) do
      :ok = :mnesia.delete({:leases, ip})
      [Records.to_lease(record)]
    else
      _ -> []
    end
  end

  defp reclaimable?(lease_record(state: :expired), _now), do: true

  defp reclaimable?(lease_record(expires_at: expires_at), now),
    do: DateTime.compare(expires_at, now) == :lt

  # ── Match specs on expires_at ──────────────────────────────────────────────

  # Match-spec guard: the value bound to `var` is a DateTime that ms_expires/3
  # can compare: ISO calendar, in UTC. Every expires_at Shatter writes is one
  # (DateTime.utc_now/0, DateTime.add/3); records that fail it are left to
  # DateTime.compare/2.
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
  @spec ms_expires(:> | :<, atom(), DateTime.t()) :: tuple()
  def ms_expires(op, var, %DateTime{} = now) when op in [:>, :<] do
    %DateTime{year: y, month: mo, day: d, hour: h, minute: mi, second: s, microsecond: {us, _}} =
      now |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)

    fields = for key <- [:year, :month, :day, :hour, :minute, :second], do: {:map_get, key, var}
    microsecond = {:element, 1, {:map_get, :microsecond, var}}

    # {{...}} builds a tuple in a match spec.
    {op, {List.to_tuple(fields ++ [microsecond])}, {{y, mo, d, h, mi, s, us}}}
  end
end
