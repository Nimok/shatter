defmodule Shatter.Telemetry do
  @moduledoc """
  The `:telemetry` events Shatter emits, and the functions that emit them.

  Every event is a single point in time (no spans), so every event carries the
  same measurements: `%{count: 1}`. Counting handlers (e.g.
  `Telemetry.Metrics.counter/2`) need nothing else; the time of the event is
  the time the handler runs. Addresses and MACs in metadata use the store's
  types: `ip` is an `:inet.ip4_address()` tuple and `mac` the raw hardware
  address binary, exactly as on `Shatter.Lease` (use `format_mac/1` to print
  one).

  ## Lease events

    * `[:shatter, :lease, :offered]` — `%{ip, mac, node}`. `Shatter.Allocator.allocate/3`
      chose an address for a DHCPOFFER. An offer is not a lease: the client may
      take another server's offer, and the record lapses after a lease duration
      if the client never sends its REQUEST.

    * `[:shatter, :lease, :granted]` — `%{ip, mac, node}`. A lease was bound and
      the server will ACK it: `Shatter.Allocator.bind/4` (SELECTING) or
      `Shatter.Allocator.renew/4` (RENEWING, REBINDING, INIT-REBOOT) succeeded.
      "Granted" means what the client is told with a DHCPACK, so it fires on
      every ACK-producing grant, renewals included (a renewal grants a fresh
      lease duration), and not on offers, which are `:offered`. `node` is the
      node that granted it (`Shatter.Lease.granted_by_node`).

    * `[:shatter, :lease, :released]` — `%{ip, mac}`. A client gave its address
      back (DHCPRELEASE, `Shatter.Allocator.release/2`); the address is free at
      once.

    * `[:shatter, :lease, :declined]` — `%{ip, mac}`. A client reported its
      address in use on the network (DHCPDECLINE, `Shatter.Allocator.decline/3`);
      the address is withheld for one lease duration.

    * `[:shatter, :lease, :expired]` — `%{ip, mac}`. `Shatter.LeaseReaper`
      deleted the lease record (once per deleted lease). This counts every
      reclaimed record: leases that ran out, released leases (marked `:expired`
      by RELEASE, so they also emitted `:released` earlier), lapsed offers and
      declined addresses whose hold ended.

    * `[:shatter, :lease, :allocation_failed]` — `%{mac, reason}`. An allocator
      call that would give the client an address — `allocate/3`, `bind/4` or
      `renew/4` — returned `{:error, reason}`: `:pool_exhausted`, `:taken`,
      `:not_found` (renew of a lease this server has no record of), or a
      Mnesia abort reason; `:no_majority` when this node is in a minority partition.

  ## Cluster events

    * `[:shatter, :cluster, :node_up]` — `%{node}`. A node connected to this one
      (`Shatter.Cluster.NodeMonitor`).
    * `[:shatter, :cluster, :node_down]` — `%{node}`. A node disconnected.
    * `[:shatter, :partition, :quorum_lost]` — `%{}`. A Mnesia transaction was
      aborted with `{:no_majority, table}`: this node cannot reach a majority of
      the table's replicas. Detected in `Shatter.Store.transaction/1`, which
      every transaction (allocator and store) goes through.
    * `[:shatter, :partition, :healed]` — `%{reloaded_from}`. After a partition
      healed, this node (on the minority side) threw away its copy of the
      tables and reloaded them from `reloaded_from` (a list of nodes on the
      majority side); see `Shatter.Cluster.Healer`.
  """

  alias Shatter.Lease

  @measurements %{count: 1}

  @doc "All events this module emits."
  @spec events() :: [[atom()]]
  def events do
    [
      [:shatter, :lease, :offered],
      [:shatter, :lease, :granted],
      [:shatter, :lease, :released],
      [:shatter, :lease, :declined],
      [:shatter, :lease, :expired],
      [:shatter, :lease, :allocation_failed],
      [:shatter, :cluster, :node_up],
      [:shatter, :cluster, :node_down],
      [:shatter, :partition, :quorum_lost],
      [:shatter, :partition, :healed]
    ]
  end

  @spec lease_offered(Lease.t()) :: :ok
  def lease_offered(%Lease{} = l),
    do: emit([:shatter, :lease, :offered], %{ip: l.ip, mac: l.mac, node: l.granted_by_node})

  @spec lease_granted(Lease.t()) :: :ok
  def lease_granted(%Lease{} = l),
    do: emit([:shatter, :lease, :granted], %{ip: l.ip, mac: l.mac, node: l.granted_by_node})

  @spec lease_released(Lease.t()) :: :ok
  def lease_released(%Lease{} = l),
    do: emit([:shatter, :lease, :released], %{ip: l.ip, mac: l.mac})

  @spec lease_declined(Lease.t()) :: :ok
  def lease_declined(%Lease{} = l),
    do: emit([:shatter, :lease, :declined], %{ip: l.ip, mac: l.mac})

  @spec lease_expired(Lease.t()) :: :ok
  def lease_expired(%Lease{} = l), do: emit([:shatter, :lease, :expired], %{ip: l.ip, mac: l.mac})

  @spec allocation_failed(binary(), term()) :: :ok
  def allocation_failed(mac, reason),
    do: emit([:shatter, :lease, :allocation_failed], %{mac: mac, reason: reason})

  @spec node_up(node()) :: :ok
  def node_up(node), do: emit([:shatter, :cluster, :node_up], %{node: node})

  @spec node_down(node()) :: :ok
  def node_down(node), do: emit([:shatter, :cluster, :node_down], %{node: node})

  @spec quorum_lost() :: :ok
  def quorum_lost, do: emit([:shatter, :partition, :quorum_lost], %{})

  @spec partition_healed([node()]) :: :ok
  def partition_healed(nodes), do: emit([:shatter, :partition, :healed], %{reloaded_from: nodes})

  @doc ~S'Formats a hardware address as lowercase colon-separated hex: `"aa:bb:cc:dd:ee:ff"`.'
  @spec format_mac(binary()) :: String.t()
  def format_mac(mac) when is_binary(mac),
    do: Enum.map_join(:binary.bin_to_list(mac), ":", &Base.encode16(<<&1>>, case: :lower))

  defp emit(event, metadata), do: :telemetry.execute(event, @measurements, metadata)
end
