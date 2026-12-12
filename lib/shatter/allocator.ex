defmodule Shatter.Allocator do
  @moduledoc """
  Lease decisions. Each public function runs in one Mnesia transaction, so the
  check of the record currently at an address and the write that follows it
  cannot interleave with another process or node.

  The `:leases` table holds one record per IP. A record *holds* its address
  while `expires_at` is in the future and its state is:

    * `:offered` or `:bound` — held for the record's `mac`;
    * `:declined` — held for no one: a client reported the address in use on
      the network (DHCPDECLINE), so it is kept out of allocation for one lease
      duration of its pool. `mac` is the client that declined it.

  `:expired` records, and any record past `expires_at`, hold nothing.

  A client with no lease in the pool is offered the next free address after
  the one this node offered last (next-fit, wrapping at the end of the range),
  not the lowest free one: finding it takes a few record reads instead of a
  scan of the whole table, and a released address is not handed straight to
  the next client. Each node starts its search at its own offset into the
  range (`start_offset/2`), so the nodes of a cluster answering the same
  broadcast DISCOVERs don't all contend for the same addresses.

  An `:offered` record holds its address only briefly: `offer_hold_seconds`
  (config, default 60 s) or the pool's lease duration if that is shorter.
  The full lease starts at the ACK. The handler also withdraws an offer the
  client turns down (`withdraw_offer/2`), so unanswered or declined offers
  don't keep addresses out of the pool (RFC 2131 §3.1 step 4).

  Every function that writes checks, inside its transaction, that the pool
  still exists: a pool deleted mid-exchange gets `{:error, :no_pool}`.

  ## One client, one address

  `allocate/3` first takes a cluster-wide lock on the client's MAC (a Mnesia
  global lock on every node holding a `:leases` replica), so allocations for
  one MAC run one after another, on one node or on several. Every node answers
  a broadcast DISCOVER, and without the lock two nodes could each find no
  lease for the client and offer it different addresses. With it, a client is
  never offered two addresses and never has two lease records. Allocations
  for different MACs do not contend on it.

  Under that lock the client's lease is looked up with a dirty read of the
  `mac` index, which takes no lock: a transactional index read would lock the
  whole table against every other allocation in flight. The dirty read only
  names candidates. Each is read again under its record's write lock, and
  only that read decides whether it is still this MAC's active lease.

  Every successful call emits a `Shatter.Telemetry` lease event (`:offered`,
  `:granted`, `:released`, `:declined`), and an error from `allocate/3`,
  `bind/4` or `renew/4` emits `:allocation_failed`. Transactions run through
  `Shatter.Store.transaction/1`, which reports quorum loss.

  ## Partitions

  Every call that hands out an address takes a write lock, and both tables
  have `majority: true`, so on a node that cannot reach a majority of the
  replicas each of them returns `{:error, :no_majority}`: the DHCP exchange is
  dropped (no OFFER, no ACK) and the client retries, reaching a node on the
  majority side.
  """

  alias Shatter.{Lease, Pool, Store, Telemetry}

  @typedoc "Client details recorded on the lease when present (options 12 and 61)."
  @type client_opts :: [hostname: binary() | nil, client_id: binary() | nil]

  @doc """
  Finds this MAC's active lease in `pool`, or offers a free address.

  `requested_ip:` (DISCOVER option 50) is honoured when the MAC has no active
  lease in the pool and that address is in the pool and free.
  """
  @spec allocate(binary(), Pool.t(), [{:requested_ip, :inet.ip4_address() | nil} | {atom(), term()}]) ::
          {:ok, Lease.t()} | {:error, :pool_exhausted} | {:error, term()}
  def allocate(mac, %Pool{} = pool, opts \\ []) do
    transaction(fn ->
      now = DateTime.utc_now()
      ensure_pool!(pool)
      lock_mac(mac)

      case find_active_lease(mac, pool, now) do
        {:ok, lease} ->
          lease

        :error ->
          ip =
            requested_free_ip(pool, opts[:requested_ip], now) || next_free_ip(pool, now) ||
              :mnesia.abort(:pool_exhausted)

          write(%Lease{
            ip: ip,
            mac: mac,
            expires_at: DateTime.add(now, min(pool.lease_duration_seconds, offer_hold_seconds()), :second),
            state: :offered,
            hostname: opts[:hostname],
            client_id: opts[:client_id],
            granted_by_node: node()
          })
      end
    end)
    |> report(mac, &Telemetry.lease_offered/1)
  end

  @doc """
  Binds `ip` to `mac` for a full lease duration (SELECTING: the REQUEST for an
  address this server offered). Succeeds when the record at `ip` is this
  MAC's, absent, or holds nothing; `{:error, :taken}` when it holds the address
  for another MAC, or the address is declined — e.g. the offer expired and the
  address went to someone else before this REQUEST arrived.
  """
  @spec bind(binary(), :inet.ip4_address(), Pool.t(), client_opts()) ::
          {:ok, Lease.t()} | {:error, :taken} | {:error, term()}
  def bind(mac, ip, %Pool{} = pool, opts \\ []), do: mac |> claim(ip, pool, opts, false) |> report(mac, &Telemetry.lease_granted/1)

  @doc """
  Extends this MAC's lease on `ip` (RENEWING, REBINDING, INIT-REBOOT).

  Like `bind/4`, but the record at `ip` must be this MAC's — active, or lapsed
  and not taken since. `{:error, :taken}` when the address is held for another
  MAC or declined; `{:error, :not_found}` when there is no record of this
  client on it (RFC 2131 §4.3.2: the server then stays silent).
  """
  @spec renew(binary(), :inet.ip4_address(), Pool.t(), client_opts()) ::
          {:ok, Lease.t()} | {:error, :taken | :not_found} | {:error, term()}
  def renew(mac, ip, %Pool{} = pool, opts \\ []), do: mac |> claim(ip, pool, opts, true) |> report(mac, &Telemetry.lease_granted/1)

  @doc """
  DHCPRELEASE: marks this MAC's lease on `ip` `:expired`, which frees the
  address at once. `{:error, :not_found}` if the lease there is not this MAC's.
  """
  @spec release(binary(), :inet.ip4_address()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def release(mac, ip) do
    transaction(fn ->
      case read(ip) do
        %Lease{mac: ^mac, state: state} = lease when state in [:offered, :bound] -> write(%{lease | state: :expired})
        _ -> :mnesia.abort(:not_found)
      end
    end)
    |> on_ok(&Telemetry.lease_released/1)
  end

  @doc """
  DHCPDECLINE: the client found `ip` in use on the network. Only the client the
  address was leased to can decline it (so a client cannot take arbitrary
  addresses out of the pool); the address is then held as `:declined` for one
  lease duration of `pool`. `{:error, :not_found}` otherwise.
  """
  @spec decline(binary(), :inet.ip4_address(), Pool.t()) :: {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def decline(mac, ip, %Pool{} = pool) do
    transaction(fn ->
      case read(ip) do
        %Lease{mac: ^mac, state: state} = lease when state in [:offered, :bound] ->
          expires_at = DateTime.add(DateTime.utc_now(), pool.lease_duration_seconds, :second)
          write(%{lease | state: :declined, expires_at: expires_at, granted_by_node: node()})

        _ ->
          :mnesia.abort(:not_found)
      end
    end)
    |> on_ok(&Telemetry.lease_declined/1)
  end

  @doc """
  Withdraws this server's offer of `ip` to `mac`: the client chose another
  server, or never answered. Only an `:offered` record of this MAC is removed;
  a bound lease (a client re-DISCOVERing while bound is offered its lease) and
  anyone else's record are left alone. Returns `:ok` either way.
  """
  @spec withdraw_offer(binary(), :inet.ip4_address()) :: :ok | {:error, term()}
  def withdraw_offer(mac, ip) do
    transaction(fn ->
      case read(ip) do
        %Lease{mac: ^mac, state: :offered} -> :mnesia.delete({:leases, ip})
        _ -> :ok
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Forgets a deleted pool's next-fit cursor on this node and every connected
  node. `Shatter.Store.delete_pool/1` calls it after the delete commits, so a
  pool re-created with the same id starts from a fresh cursor.

  The other nodes are told with a fire-and-forget `:erpc.multicast/4`, not
  left to notice lazily: no node ever allocates from a deleted pool, so
  nothing would trigger a lazy erase. A node that is unreachable at that
  moment keeps its entry; the cursor is only a hint, so that is harmless.
  Erasing a `persistent_term` triggers a global GC scan, acceptable for
  something as rare as deleting a pool.
  """
  @spec forget_pool(term()) :: :ok
  def forget_pool(pool_id) do
    :erpc.multicast(Node.list(), __MODULE__, :erase_cursor, [pool_id])
    erase_cursor(pool_id)
  end

  @doc false
  # The local half of forget_pool/1, also the target of its multicast.
  @spec erase_cursor(term()) :: :ok
  def erase_cursor(pool_id) do
    _ = :persistent_term.erase(cursor_key(pool_id))
    :ok
  end

  @doc """
  The offset into a pool of `size` addresses at which `node`'s cursor starts.
  Each node starts in a different part of the range, so during a broadcast
  DISCOVER storm the nodes don't all probe, and collide on, the same addresses.

  The name is hashed as a string: `:erlang.phash2/2` on the atom maps names
  that differ only in their last character (`n1@host`, `n2@host`) to adjacent
  or equal offsets.
  """
  @spec start_offset(node(), pos_integer()) :: non_neg_integer()
  def start_offset(node, size), do: :erlang.phash2(Atom.to_string(node), size)

  @doc false
  # For tests: start the pool's next-fit search at the beginning of its range.
  @spec reset_cursor(term()) :: :ok
  def reset_cursor(pool_id) do
    pool_id |> cursor_ref(fn -> 0 end) |> :atomics.put(1, 0)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp claim(mac, ip, pool, opts, own_record_required?) do
    transaction(fn ->
      now = DateTime.utc_now()
      ensure_pool!(pool)
      # The REQUEST path takes the same per-MAC lock as allocate/3, so a
      # DISCOVER for this MAC cannot write an :offered record between this
      # bind's read and its write. Same lock id, same nodes; locked first,
      # before any record lock, as everywhere else.
      lock_mac(mac)

      case read(ip) do
        %Lease{mac: ^mac, state: state} = own when state != :declined ->
          write(bound(own, pool, opts, now))

        %Lease{} = other ->
          cond do
            held?(other, now) -> :mnesia.abort(:taken)
            own_record_required? -> :mnesia.abort(:not_found)
            true -> write(bound(%Lease{ip: ip, mac: mac, expires_at: now, state: :bound}, pool, opts, now))
          end

        nil when own_record_required? ->
          :mnesia.abort(:not_found)

        nil ->
          write(bound(%Lease{ip: ip, mac: mac, expires_at: now, state: :bound}, pool, opts, now))
      end
    end)
  end

  # The lease runs from the ACK: option 51 promises the client a full
  # lease_duration_seconds from now. Client details only overwrite when sent.
  defp bound(%Lease{} = lease, %Pool{lease_duration_seconds: dur}, opts, now) do
    %{
      lease
      | state: :bound,
        expires_at: DateTime.add(now, dur, :second),
        hostname: opts[:hostname] || lease.hostname,
        client_id: opts[:client_id] || lease.client_id,
        granted_by_node: node()
    }
  end

  # Serialises allocations for one MAC across the cluster: every node answers
  # a broadcast DISCOVER, and they must all offer the client the same address
  # rather than each write a record of its own. The lock is taken on every node
  # that holds a `:leases` replica, and Mnesia releases it on a node only once
  # that node has applied the commit, so the holder sees what the previous
  # holder wrote and `find_active_lease/3` can read the mac index dirty.
  # Different MACs never contend. It is not the majority check: the record
  # write locks that follow are.
  defp lock_mac(mac), do: :mnesia.lock({:global, {__MODULE__, :mac, mac}, :mnesia.table_info(:leases, :where_to_write)}, :write)

  # Only a lease inside this pool's range counts: a client that moved to another
  # subnet must not be handed back an address from its old pool.
  #
  # A transactional index_read would read-lock the whole `:leases` table, which
  # conflicts with every allocation in flight. So the index is read dirty, under
  # `lock_mac/1`, and only picks candidates: each is read again under its
  # record write lock, newest first, and returned only if it is still this
  # MAC's and active. The write lock is also what makes a node in a minority
  # partition offer nothing at all, not even a client's existing lease: Mnesia
  # checks majority on write locks.
  defp find_active_lease(mac, %Pool{} = pool, now) do
    :mnesia.dirty_index_read(:leases, mac, :mac)
    |> Enum.map(&record_to_lease/1)
    |> Enum.filter(&(Lease.active?(&1, now) and Pool.contains?(pool, &1.ip)))
    |> Enum.sort_by(& &1.expires_at, {:desc, DateTime})
    |> Enum.find_value(:error, fn %Lease{ip: ip} ->
      case read(ip, :write) do
        %Lease{mac: ^mac} = lease -> if Lease.active?(lease, now), do: {:ok, lease}
        _ -> nil
      end
    end)
  end

  defp requested_free_ip(_pool, nil, _now), do: nil

  defp requested_free_ip(pool, ip, now) do
    free? =
      case read(ip) do
        nil -> true
        lease -> not held?(lease, now)
      end

    if Pool.contains?(pool, ip) and free?, do: ip
  end

  # Next-fit search for a free address. Each pool has a per-node cursor (a
  # hint, not state: losing it or racing on it never affects correctness),
  # starting at start_offset/2 and erased by forget_pool/1. An
  # allocation reserves the cursor's offset with one atomic add, so concurrent
  # handlers start at different addresses, then reads candidates one by one from
  # there, wrapping at the end of the range. Each `read/1` takes a record read
  # lock and the `write/1` of the chosen address a write lock, so two
  # transactions (on any node) can never both offer it, exactly as with a
  # table scan. The cost is one read per held address walked over (usually
  # none) instead of a scan of the whole `:leases` table under a table lock.
  #
  # When `@probe_limit` candidates in a row are held (a nearly full or
  # fragmented pool) it falls back to one table scan, still starting at the
  # cursor, so the worst case stays that of the plain scan.
  @probe_limit 64

  defp next_free_ip(%Pool{} = pool, now) do
    size = Pool.size(pool)
    cursor = cursor(pool)
    start = rem(:atomics.add_get(cursor, 1, 1) - 1, size)

    offset =
      probe(pool, size, start, 0, min(size, @probe_limit), now) || scan(pool, size, start, now)

    if offset do
      # The next allocation starts after this one. The add above already
      # points the cursor at start + 1.
      if offset != start, do: :atomics.put(cursor, 1, offset + 1)
      Pool.ip_at(pool, offset)
    end
  end

  defp probe(_pool, _size, _start, limit, limit, _now), do: nil

  defp probe(pool, size, start, i, limit, now) do
    offset = rem(start + i, size)
    lease = read(Pool.ip_at(pool, offset))

    if lease && held?(lease, now), do: probe(pool, size, start, i + 1, limit, now), else: offset
  end

  defp scan(pool, size, start, now) do
    taken =
      :mnesia.match_object({:leases, :_, :_, :_, :_, :_, :_, :_, :_})
      |> Enum.map(&record_to_lease/1)
      |> Enum.filter(&held?(&1, now))
      |> MapSet.new(& &1.ip)

    Enum.find_value(0..(size - 1)//1, fn i ->
      offset = rem(start + i, size)
      if not MapSet.member?(taken, Pool.ip_at(pool, offset)), do: offset
    end)
  end

  defp cursor(%Pool{id: id} = pool), do: cursor_ref(id, fn -> start_offset(node(), Pool.size(pool)) end)

  defp cursor_ref(pool_id, start_fun) do
    key = cursor_key(pool_id)

    case :persistent_term.get(key, nil) do
      nil ->
        # Two racing first allocations may each create one; either is fine.
        ref = :atomics.new(1, signed: false)
        :atomics.put(ref, 1, start_fun.())
        :persistent_term.put(key, ref)
        ref

      ref ->
        ref
    end
  end

  defp cursor_key(pool_id), do: {__MODULE__, :cursor, pool_id}

  defp ensure_pool!(%Pool{id: id}) do
    if :mnesia.read(:pools, id) == [], do: :mnesia.abort(:no_pool)
  end

  defp offer_hold_seconds, do: Application.get_env(:shatter, :offer_hold_seconds, 60)

  # Like Lease.active?/2, but a declined address is also held (for no one).
  defp held?(%Lease{state: state, expires_at: expires_at}, now) do
    state in [:offered, :bound, :declined] and DateTime.compare(expires_at, now) == :gt
  end

  defp transaction(fun), do: Store.transaction(fun)

  # Telemetry for a call that gives the client an address: the success event,
  # or :allocation_failed.
  defp report({:ok, lease} = result, _mac, on_success) do
    on_success.(lease)
    result
  end

  defp report({:error, reason} = result, mac, _on_success) do
    Telemetry.allocation_failed(mac, reason)
    result
  end

  defp on_ok({:ok, lease} = result, fun) do
    fun.(lease)
    result
  end

  defp on_ok(result, _fun), do: result

  defp read(ip, lock \\ :read) do
    case :mnesia.read(:leases, ip, lock) do
      [record] -> record_to_lease(record)
      [] -> nil
    end
  end

  defp write(%Lease{} = lease) do
    :ok = :mnesia.write(lease_record(lease))
    lease
  end

  defp lease_record(%Lease{} = l) do
    {:leases, l.ip, l.mac, l.expires_at, l.state, l.hostname, l.client_id, l.requested_options, l.granted_by_node}
  end

  defp record_to_lease({:leases, ip, mac, expires_at, state, hostname, client_id, requested_options, granted_by_node}) do
    %Lease{ip: ip, mac: mac, expires_at: expires_at, state: state, hostname: hostname, client_id: client_id, requested_options: requested_options, granted_by_node: granted_by_node}
  end
end
