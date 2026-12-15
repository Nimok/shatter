defmodule Shatter.Pool do
  @moduledoc false

  alias Shatter.IP

  @enforce_keys [
    :id,
    :range_start,
    :range_end,
    :subnet_mask,
    :gateway,
    :dns_servers,
    :lease_duration_seconds
  ]
  defstruct [
    :id,
    :range_start,
    :range_end,
    :subnet_mask,
    :gateway,
    :dns_servers,
    :lease_duration_seconds,
    local: false
  ]

  @type ip :: IP.t()
  @type t :: %__MODULE__{}

  @spec ip_range(t()) :: [ip()]
  def ip_range(%__MODULE__{range_start: start, range_end: stop}) do
    start_int = IP.to_int(start)
    stop_int = IP.to_int(stop)
    Enum.map(start_int..stop_int, &IP.from_int/1)
  end

  @doc "The number of addresses in the pool's range."
  @spec size(t()) :: pos_integer()
  def size(%__MODULE__{range_start: start, range_end: stop}),
    do: IP.to_int(stop) - IP.to_int(start) + 1

  @doc "The address `offset` places after the start of the range (`0 <= offset < size(pool)`)."
  @spec ip_at(t(), non_neg_integer()) :: ip()
  def ip_at(%__MODULE__{range_start: start}, offset), do: IP.from_int(IP.to_int(start) + offset)

  @spec contains?(t(), ip()) :: boolean()
  def contains?(%__MODULE__{range_start: start, range_end: stop}, ip) do
    IP.to_int(ip) in IP.to_int(start)..IP.to_int(stop)
  end

  @doc "Whether `ip` is on the pool's subnet (its range may be only part of it)."
  @spec same_subnet?(t(), ip()) :: boolean()
  def same_subnet?(%__MODULE__{range_start: start, subnet_mask: mask}, ip),
    do: IP.same_subnet?(ip, start, mask)
end
