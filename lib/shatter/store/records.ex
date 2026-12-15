defmodule Shatter.Store.Records do
  @moduledoc """
  The layout of the Mnesia records in the `:leases` and `:pools` tables, and
  their conversion to and from `Shatter.Lease` and `Shatter.Pool`.

  The record macros (`lease_record/1`, `pool_record/1`) build and match the
  raw tuples; `lease_record(_: :_)` is the match-all pattern, and a match-spec
  head sets the fields it binds, e.g. `lease_record(ip: :"$1", _: :_)`.
  Use them through `import Shatter.Store.Records`.
  """

  require Record

  alias Shatter.{Lease, Pool}

  @lease_fields [
    ip: nil,
    mac: nil,
    expires_at: nil,
    state: nil,
    hostname: nil,
    client_id: nil,
    requested_options: nil,
    granted_by_node: nil
  ]
  @pool_fields [
    id: nil,
    range_start: nil,
    range_end: nil,
    subnet_mask: nil,
    gateway: nil,
    dns_servers: nil,
    lease_duration_seconds: nil,
    local: false
  ]

  Record.defrecord(:lease_record, :leases, @lease_fields)
  Record.defrecord(:pool_record, :pools, @pool_fields)

  @doc "The attributes of the `:leases` table."
  @spec lease_attrs() :: [atom()]
  def lease_attrs, do: Keyword.keys(@lease_fields)

  @doc "The attributes of the `:pools` table."
  @spec pool_attrs() :: [atom()]
  def pool_attrs, do: Keyword.keys(@pool_fields)

  @doc "The attributes of a `:pools` table from before pools had `local`."
  @spec old_pool_attrs() :: [atom()]
  def old_pool_attrs, do: pool_attrs() -- [:local]

  @doc "Turns a record of the old `:pools` layout (without `local`) into the current one."
  @spec migrate_old_pool(tuple()) :: tuple()
  def migrate_old_pool({_, id, rs, re, sm, gw, dns, dur}),
    do: {:pools, id, rs, re, sm, gw, dns, dur, true}

  @spec from_lease(Lease.t()) :: tuple()
  def from_lease(%Lease{} = l) do
    lease_record(
      ip: l.ip,
      mac: l.mac,
      expires_at: l.expires_at,
      state: l.state,
      hostname: l.hostname,
      client_id: l.client_id,
      requested_options: l.requested_options,
      granted_by_node: l.granted_by_node
    )
  end

  @spec to_lease(tuple()) :: Lease.t()
  def to_lease(
        lease_record(
          ip: ip,
          mac: mac,
          expires_at: expires_at,
          state: state,
          hostname: hostname,
          client_id: client_id,
          requested_options: requested_options,
          granted_by_node: granted_by_node
        )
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

  @spec from_pool(Pool.t()) :: tuple()
  def from_pool(%Pool{} = p) do
    pool_record(
      id: p.id,
      range_start: p.range_start,
      range_end: p.range_end,
      subnet_mask: p.subnet_mask,
      gateway: p.gateway,
      dns_servers: p.dns_servers,
      lease_duration_seconds: p.lease_duration_seconds,
      local: p.local
    )
  end

  # An 8-element record is a pool of the old layout read before the migration
  # (a table that has not been transformed yet): not local.
  @spec to_pool(tuple()) :: Pool.t()
  def to_pool(
        pool_record(
          id: id,
          range_start: range_start,
          range_end: range_end,
          subnet_mask: subnet_mask,
          gateway: gateway,
          dns_servers: dns_servers,
          lease_duration_seconds: dur,
          local: local
        )
      ) do
    %Pool{
      id: id,
      range_start: range_start,
      range_end: range_end,
      subnet_mask: subnet_mask,
      gateway: gateway,
      dns_servers: dns_servers,
      lease_duration_seconds: dur,
      local: local
    }
  end

  def to_pool({:pools, id, range_start, range_end, subnet_mask, gateway, dns_servers, dur}) do
    %Pool{
      id: id,
      range_start: range_start,
      range_end: range_end,
      subnet_mask: subnet_mask,
      gateway: gateway,
      dns_servers: dns_servers,
      lease_duration_seconds: dur,
      local: false
    }
  end
end
