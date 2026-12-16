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
  broadcast DISCOVERs don't all contend for the same addresses. Past a long
  run of held addresses, the search goes on with dirty reads, which take no
  lock, shared out between the allocations walking the run at the same time,
  and re-reads each free address it finds under its record write lock. No
  allocation takes a lock on the whole table. The cursor is only a hint: the
  record locks are what keep two transactions, on any nodes, from offering the
  same address.

  An `:offered` record holds its address only briefly: `offer_hold_seconds`
  (config, default 60 s) or the pool's lease duration if that is shorter.
  The full lease starts at the ACK. On a single node the handler also
  withdraws an offer the client turns down (`withdraw_offer/2`), so
  unanswered or declined offers don't keep addresses out of the pool (RFC
  2131 §3.1 step 4). In a cluster an offer is shared by every node that
  answered the DISCOVER, so it is left to lapse at the end of its hold instead
  (see `withdraw_offer/2`).

  Every function that writes checks, inside its transaction, that the pool
  still exists: a pool deleted mid-exchange gets `{:error, :no_pool}`.

  ## One client, one address

  Every call that gives a client an address (`allocate/3`, `bind/4`,
  `renew/4`) first takes a cluster-wide lock on the client's MAC (a Mnesia
  global lock on every node holding a `:leases` replica), so they run one
  after another for one MAC, on one node or on several. Every node answers a
  broadcast DISCOVER, and without the lock two nodes could each find no lease
  for the client and offer it different addresses. Calls for different MACs
  do not contend on it. The lock always comes before any record lock.

  A REQUEST binds the address it names, which need not be the one a DISCOVER
  just offered: an INIT-REBOOT client asks for its old address, and may send
  a DISCOVER at the same time. So `bind/4` and `renew/4` also drop the
  client's other active records in the pool. With the lock, whichever of the
  two runs second sees what the first wrote: either the allocation finds the
  bound lease and offers it, or the claim finds the offer and drops it. So a
  client is never offered two addresses and never has two active lease
  records in a pool.

  This is deliberate even when the dropped record is a bound lease: a client
  bound to Y that INIT-REBOOTs for its lapsed, untaken old address X is
  granted X, and Y is freed. RFC 2131 does not settle the case. §4.3.2 says
  to NAK a requested address that is "incorrect", without defining the word,
  and §4.3.1 prefers giving a client back its previous address when it is
  free. Granting X disrupts the client least. ISC dhcpd behaves the same way
  with `one-lease-per-client`, on the same assumption: a client has forgotten
  every lease its REQUEST does not name.

  Under that lock the client's leases are looked up with a dirty read of the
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

  import Shatter.Store.Records, only: [lease_record: 1]

  alias Shatter.{IP, Lease, Pool, Store, Telemetry}
  alias Shatter.Store.Records

  @typedoc "Client details recorded on the lease when present (options 12 and 61)."
  @type client_opts :: [hostname: binary() | nil, client_id: binary() | nil]

  @doc """
  Finds this MAC's active lease in `pool`, or offers a free address.

  `requested_ip:` (DISCOVER option 50) is honoured when the MAC has no active
  lease in the pool and that address is in the pool and free.
  """
  @spec allocate(binary(), Pool.t(), [
          {:requested_ip, :inet.ip4_address() | nil} | {atom(), term()}
        ]) ::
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
            expires_at:
              DateTime.add(now, min(pool.lease_duration_seconds, offer_hold_seconds()), :second),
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

  The MAC's other active records in the pool are dropped: the client has one
  address there, the one it is bound to (see "One client, one address").
  """
  @spec bind(binary(), :inet.ip4_address(), Pool.t(), client_opts()) ::
          {:ok, Lease.t()} | {:error, :taken} | {:error, term()}
  def bind(mac, ip, %Pool{} = pool, opts \\ []),
    do: mac |> claim(ip, pool, opts, false) |> report(mac, &Telemetry.lease_granted/1)

  @doc """
  Extends this MAC's lease on `ip` (RENEWING, REBINDING, INIT-REBOOT).

  Like `bind/4`, but the record at `ip` must be this MAC's — active, or lapsed
  and not taken since. `{:error, :taken}` when the address is held for another
  MAC or declined; `{:error, :not_found}` when there is no record of this
  client on it (RFC 2131 §4.3.2: the server then stays silent). Like
  `bind/4`, it drops the MAC's other active records in the pool.
  """
  @spec renew(binary(), :inet.ip4_address(), Pool.t(), client_opts()) ::
          {:ok, Lease.t()} | {:error, :taken | :not_found} | {:error, term()}
  def renew(mac, ip, %Pool{} = pool, opts \\ []),
    do: mac |> claim(ip, pool, opts, true) |> report(mac, &Telemetry.lease_granted/1)

  @doc """
  DHCPRELEASE: marks this MAC's lease on `ip` `:expired`, which frees the
  address at once. `{:error, :not_found}` if the lease there is not this MAC's.
  """
  @spec release(binary(), :inet.ip4_address()) ::
          {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
  def release(mac, ip) do
    transaction(fn ->
      case read(ip) do
        %Lease{mac: ^mac, state: state} = lease when state in [:offered, :bound] ->
          write(%{lease | state: :expired})

        _ ->
          :mnesia.abort(:not_found)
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
  @spec decline(binary(), :inet.ip4_address(), Pool.t()) ::
          {:ok, Lease.t()} | {:error, :not_found} | {:error, term()}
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

  In a cluster it removes nothing and returns `:shared`. Every node that
  answers a broadcast DISCOVER offers the client the same record (see "One
  client, one address"), and no node can tell whether a peer's exchange is
  about to bind it: the client may have chosen that peer (a REQUEST naming
  another server), or answer it after this node's exchange timed out.
  Deleting the record would free the address for another client before the
  peer binds it, and the client would get a NAK. An offer no node binds still
  frees its address when its hold passes (`offer_hold_seconds`), and the lease
  reaper deletes the record. A node is alone when no other node holds an
  active `:leases` replica, so a node of a cluster whose peers are down
  withdraws offers again (though without a majority it makes none).
  """
  @spec withdraw_offer(binary(), :inet.ip4_address()) :: :ok | :shared | {:error, term()}
  def withdraw_offer(mac, ip) do
    transaction(fn ->
      cond do
        :mnesia.table_info(:leases, :where_to_write) != [node()] -> :shared
        match?(%Lease{mac: ^mac, state: :offered}, read(ip)) -> :mnesia.delete({:leases, ip})
        true -> :ok
      end
    end)
    |> case do
      {:ok, :shared} -> :shared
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

  # Under the per-MAC lock, like allocate/3: the claim and a DISCOVER's
  # allocation for the same client run one after the other, so whichever runs
  # second sees what the first wrote. The client's other active records in the
  # pool are dropped, so the address it is bound to is its only one there.
  defp claim(mac, ip, pool, opts, own_record_required?) do
    transaction(fn ->
      now = DateTime.utc_now()
      ensure_pool!(pool)
      lock_mac(mac)

      case claimable(read(ip), ip, mac, own_record_required?, now) do
        {:ok, lease} ->
          drop_other_leases(mac, ip, pool, now)
          write(bound(lease, pool, opts, now))

        {:error, reason} ->
          :mnesia.abort(reason)
      end
    end)
  end

  # The MAC's active records in `pool` other than the one at `ip`: an offer a
  # DISCOVER made just before this REQUEST, or the lease an INIT-REBOOT client
  # asking for its old address has stopped using. Each is deleted only if,
  # read again under its write lock, it is still this MAC's and active.
  defp drop_other_leases(mac, ip, pool, now) do
    for %Lease{ip: other} <- active_candidates(mac, pool, now),
        other != ip,
        still_active(other, mac, now),
        do: :mnesia.delete({:leases, other})
  end

  # The record a claim binds: the client's own, or a new one where the address
  # has no record or one that holds nothing, unless the client's own record is
  # required. A record that holds the address for someone else is :taken.
  defp claimable(%Lease{mac: mac, state: state} = own, _ip, mac, _own_required?, _now)
       when state != :declined,
       do: {:ok, own}

  defp claimable(%Lease{} = other, ip, mac, own_required?, now) do
    if held?(other, now), do: {:error, :taken}, else: claimable(nil, ip, mac, own_required?, now)
  end

  defp claimable(nil, _ip, _mac, true, _now), do: {:error, :not_found}

  defp claimable(nil, ip, mac, false, now),
    do: {:ok, %Lease{ip: ip, mac: mac, expires_at: now, state: :bound}}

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

  # Serialises allocations and claims for one MAC across the cluster: every
  # node answers a broadcast DISCOVER, and they must all offer the client the
  # same address rather than each write a record of its own; and a REQUEST
  # racing a DISCOVER must see its offer, to drop it. The lock is taken on
  # every node that holds a `:leases` replica, and Mnesia releases it on a node
  # only once that node has applied the commit, so the holder sees what the
  # previous holder wrote and `active_candidates/3` can read the mac index
  # dirty. Different MACs never contend. It is not the majority check: the record
  # write locks that follow are.
  defp lock_mac(mac),
    do:
      :mnesia.lock(
        {:global, {__MODULE__, :mac, mac}, :mnesia.table_info(:leases, :where_to_write)},
        :write
      )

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
    mac
    |> active_candidates(pool, now)
    |> Enum.sort_by(& &1.expires_at, {:desc, DateTime})
    |> Enum.find_value(:error, &still_active(&1.ip, mac, now))
  end

  # The MAC's active leases in `pool` by a dirty read of the mac index: only
  # candidates, to be read again under their record locks. Call it under
  # `lock_mac/1`, so it sees what the lock's previous holder wrote.
  defp active_candidates(mac, %Pool{} = pool, now) do
    :mnesia.dirty_index_read(:leases, mac, :mac)
    |> Enum.map(&Records.to_lease/1)
    |> Enum.filter(&(Lease.active?(&1, now) and Pool.contains?(pool, &1.ip)))
  end

  # The record at `ip`, read under its write lock, if it is still `mac`'s active lease.
  defp still_active(ip, mac, now) do
    case read(ip, :write) do
      %Lease{mac: ^mac} = lease -> if Lease.active?(lease, now), do: {:ok, lease}
      _ -> nil
    end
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
  # starting at start_offset/2 and erased by forget_pool/1. The cursor counts
  # up without wrapping; the offset into the range is its value modulo the
  # pool's size. An allocation reserves the cursor's value with one atomic add,
  # so concurrent handlers start at different addresses, then reads candidates
  # one by one from there, wrapping at the end of the range. Each `read/1`
  # takes a record lock and the `write/1` of the chosen address a write lock,
  # so two transactions (on any node) can never both offer it. The cost is one
  # read per held address walked over, usually none.
  #
  # The cursor only moves forward (`advance/2`): past each held address as it
  # is walked, and past the address taken. So handlers that hit a held run
  # together walk different parts of it, and later ones start beyond what has
  # been walked, instead of walking the same run again.
  #
  # When `@probe_limit` candidates in a row are held (a long held run, or a
  # nearly full pool), the search goes on with `walk/5`. A pool no larger than
  # the limit has then been read whole, under locks: it is full.
  @probe_limit 64

  defp next_free_ip(%Pool{} = pool, now) do
    size = Pool.size(pool)
    cursor = cursor(pool)
    reserved = :atomics.add_get(cursor, 1, 1) - 1
    limit = min(size, @probe_limit)

    offset =
      case probe(pool, size, cursor, reserved, 0, limit, now) do
        nil when limit < size -> walk(pool, size, cursor, reserved, now)
        found -> found
      end

    if offset, do: Pool.ip_at(pool, offset)
  end

  defp probe(_pool, _size, _cursor, _reserved, limit, limit, _now), do: nil

  defp probe(pool, size, cursor, reserved, d, limit, now) do
    advance(cursor, reserved + d + 1)
    offset = rem(reserved + d, size)

    if free?(read(Pool.ip_at(pool, offset)), now),
      do: offset,
      else: probe(pool, size, cursor, reserved, d + 1, limit, now)
  end

  # The search past a held run, with no table lock. A transactional
  # `match_object` here used to read-lock the whole `:leases` table: it waited
  # for every write in flight, and every allocation that hit the same run at
  # the same moment fell back to it together, each copying the table (#41).
  #
  # The walk goes on from the cursor with dirty reads, which take no lock, and
  # takes each next address with an atomic add on the cursor: handlers walking
  # together split the run between them, and each address is looked at once.
  # As in `find_active_lease/3`, the dirty read only names a candidate: it is
  # read again under its record write lock, and only that read decides whether
  # it is free. A write not yet committed is invisible to the dirty read, so
  # its address can be a candidate; the locked read waits for the commit, or
  # restarts the transaction, and sees it held. The write lock is also where
  # Mnesia checks the majority, as on the probe's path.
  #
  # Once the cursor has gone a whole lap past `reserved`, every address has
  # been looked at by this handler or another one since this search started,
  # and the pool is all but full: `last_pass/4` decides.
  defp walk(pool, size, cursor, reserved, now) do
    value = :atomics.add_get(cursor, 1, 1) - 1
    offset = rem(value, size)
    ip = Pool.ip_at(pool, offset)

    cond do
      value >= reserved + size -> last_pass(pool, size, rem(reserved, size), now)
      free?(dirty_read(ip), now) and free?(read(ip, :write), now) -> offset
      true -> walk(pool, size, cursor, reserved, now)
    end
  end

  # The exact check of an all-but-full pool. Another handler's walk may have
  # passed over a free address without taking it (its transaction restarted
  # or aborted), so one dirty select (no lock) lists the pool's held addresses
  # and every other one is read under its record write lock, in order from
  # `start`. The pool is full only when each of those reads finds it held. An
  # address freed while the search ran may be missed, as if the search had run
  # just before it was freed.
  defp last_pass(pool, size, start, now) do
    held = held_offsets(pool, now)

    Stream.concat(start..(size - 1)//1, 0..(start - 1)//1)
    |> Stream.reject(&MapSet.member?(held, &1))
    |> Enum.find(&free?(read(Pool.ip_at(pool, &1), :write), now))
  end

  # The offsets of the pool's addresses whose record holds them, by a dirty
  # select over the pool's key range. Only the key and expiry of `:offered`,
  # `:bound` and `:declined` records are copied out.
  defp held_offsets(%Pool{range_start: first, range_end: last}, now) do
    spec = [
      {lease_record(ip: :"$1", state: :"$2", expires_at: :"$3", _: :_),
       [
         {:>=, :"$1", {:const, first}},
         {:"=<", :"$1", {:const, last}},
         {:orelse, {:orelse, {:==, :"$2", :offered}, {:==, :"$2", :bound}},
          {:==, :"$2", :declined}}
       ], [{{:"$1", :"$3"}}]}
    ]

    base = IP.to_int(first)

    for {ip, expires_at} <- :mnesia.dirty_select(:leases, spec),
        DateTime.compare(expires_at, now) == :gt,
        into: MapSet.new(),
        do: IP.to_int(ip) - base
  end

  # Moves the cursor forward to `target`, never back.
  defp advance(cursor, target) do
    current = :atomics.get(cursor, 1)

    if current < target and :atomics.compare_exchange(cursor, 1, current, target) != :ok,
      do: advance(cursor, target),
      else: :ok
  end

  defp free?(nil, _now), do: true
  defp free?(%Lease{} = lease, now), do: not held?(lease, now)

  defp dirty_read(ip) do
    case :mnesia.dirty_read(:leases, ip) do
      [record] -> Records.to_lease(record)
      [] -> nil
    end
  end

  defp cursor(%Pool{id: id} = pool),
    do: cursor_ref(id, fn -> start_offset(node(), Pool.size(pool)) end)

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
      [record] -> Records.to_lease(record)
      [] -> nil
    end
  end

  defp write(%Lease{} = lease) do
    :ok = :mnesia.write(Records.from_lease(lease))
    lease
  end
end
