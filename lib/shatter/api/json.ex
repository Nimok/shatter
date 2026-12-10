defmodule Shatter.API.JSON do
  @moduledoc """
  Converts domain structs into JSON-friendly maps for the HTTP API.

  Keeps wire formatting (dotted-quad IPs, colon-separated MACs, ISO 8601
  timestamps) out of `Shatter.Store` and the domain modules.
  """

  alias Shatter.{Lease, Pool}

  @spec pool(Pool.t()) :: map()
  def pool(%Pool{} = p) do
    %{
      id: id(p.id),
      range_start: ip(p.range_start),
      range_end: ip(p.range_end),
      subnet_mask: ip(p.subnet_mask),
      gateway: ip(p.gateway),
      dns_servers: Enum.map(p.dns_servers || [], &ip/1),
      lease_duration_seconds: p.lease_duration_seconds,
      local: p.local == true
    }
  end

  @spec lease(Lease.t()) :: map()
  def lease(%Lease{} = l) do
    %{
      ip: ip(l.ip),
      mac: mac(l.mac),
      expires_at: DateTime.to_iso8601(l.expires_at),
      state: Atom.to_string(l.state),
      hostname: text(l.hostname),
      client_id: hex(l.client_id),
      granted_by_node: if(l.granted_by_node, do: Atom.to_string(l.granted_by_node))
    }
  end

  @doc """
  The string form of a pool id. Pools created over HTTP have string ids, but
  pools seeded from code (IEx, tests) may use atoms; both are addressed by this
  form in URLs.
  """
  @spec id(term()) :: String.t()
  def id(id) when is_binary(id), do: id
  def id(id) when is_atom(id), do: Atom.to_string(id)
  def id(id), do: inspect(id)

  @spec ip(:inet.ip4_address()) :: String.t()
  def ip(ip), do: ip |> :inet.ntoa() |> List.to_string()

  defp mac(mac) when is_binary(mac) do
    mac
    |> :binary.bin_to_list()
    |> Enum.map_join(
      ":",
      &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0") |> String.downcase())
    )
  end

  defp hex(nil), do: nil
  defp hex(bin) when is_binary(bin), do: Base.encode16(bin, case: :lower)

  defp text(nil), do: nil
  defp text(bin) when is_binary(bin), do: if(String.valid?(bin), do: bin, else: hex(bin))
end
