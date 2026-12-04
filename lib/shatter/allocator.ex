defmodule Shatter.Allocator do
  @moduledoc false

  alias Shatter.{Lease, Pool}

  @spec allocate(binary(), Pool.t()) :: {:ok, Lease.t()} | {:error, :pool_exhausted} | {:error, term()}
  def allocate(mac, %Pool{} = pool) do
    :mnesia.transaction(fn ->
      now = DateTime.utc_now()

      case find_active_lease(mac, pool, now) do
        {:ok, lease} ->
          lease

        {:error, :not_found} ->
          case find_available_ip(pool, now) do
            {:ok, ip} ->
              lease = build_lease(ip, mac, pool, now)
              :ok = :mnesia.write(lease_record(lease))
              lease

            {:error, :pool_exhausted} ->
              :mnesia.abort(:pool_exhausted)
          end
      end
    end)
    |> case do
      {:atomic, lease} -> {:ok, lease}
      {:aborted, :pool_exhausted} -> {:error, :pool_exhausted}
      {:aborted, reason} -> {:error, reason}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  # Only a lease inside this pool's range counts: a client that moved to another
  # subnet must not be handed back an address from its old pool.
  defp find_active_lease(mac, %Pool{} = pool, now) do
    active =
      :mnesia.index_read(:leases, mac, :mac)
      |> Enum.map(&record_to_lease/1)
      |> Enum.filter(&(active?(&1, now) and Pool.contains?(pool, &1.ip)))

    case active do
      [] -> {:error, :not_found}
      leases -> {:ok, Enum.max_by(leases, & &1.expires_at, DateTime)}
    end
  end

  defp find_available_ip(%Pool{} = pool, now) do
    taken = taken_ips(now)
    available = pool |> Pool.ip_range() |> Enum.find(&(not MapSet.member?(taken, &1)))
    if available, do: {:ok, available}, else: {:error, :pool_exhausted}
  end

  defp taken_ips(now) do
    :mnesia.match_object({:leases, :_, :_, :_, :_, :_, :_, :_, :_})
    |> Enum.map(&record_to_lease/1)
    |> Enum.filter(&active?(&1, now))
    |> MapSet.new(& &1.ip)
  end

  # `expires_at` is the source of truth for whether a lease still holds its IP;
  # the `:expired` state is only an explicit marker on top of that.
  defp active?(%Lease{state: state, expires_at: expires_at}, now) do
    state in [:offered, :bound] and DateTime.compare(expires_at, now) == :gt
  end

  defp build_lease(ip, mac, %Pool{lease_duration_seconds: dur}, now) do
    %Lease{
      ip: ip,
      mac: mac,
      expires_at: DateTime.add(now, dur, :second),
      state: :offered,
      granted_by_node: node()
    }
  end

  defp lease_record(%Lease{} = l) do
    {:leases, l.ip, l.mac, l.expires_at, l.state, l.hostname, l.client_id, l.requested_options, l.granted_by_node}
  end

  defp record_to_lease({:leases, ip, mac, expires_at, state, hostname, client_id, requested_options, granted_by_node}) do
    %Lease{ip: ip, mac: mac, expires_at: expires_at, state: state, hostname: hostname, client_id: client_id, requested_options: requested_options, granted_by_node: granted_by_node}
  end
end
