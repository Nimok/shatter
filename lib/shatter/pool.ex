defmodule Shatter.Pool do
  @moduledoc false

  import Bitwise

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

  @type ip :: {0..255, 0..255, 0..255, 0..255}
  @type t :: %__MODULE__{}

  @spec ip_range(t()) :: [ip()]
  def ip_range(%__MODULE__{range_start: start, range_end: stop}) do
    start_int = ip_to_int(start)
    stop_int = ip_to_int(stop)
    Enum.map(start_int..stop_int, &int_to_ip/1)
  end

  @doc "The number of addresses in the pool's range."
  @spec size(t()) :: pos_integer()
  def size(%__MODULE__{range_start: start, range_end: stop}),
    do: ip_to_int(stop) - ip_to_int(start) + 1

  @doc "The address `offset` places after the start of the range (`0 <= offset < size(pool)`)."
  @spec ip_at(t(), non_neg_integer()) :: ip()
  def ip_at(%__MODULE__{range_start: start}, offset), do: int_to_ip(ip_to_int(start) + offset)

  @spec contains?(t(), ip()) :: boolean()
  def contains?(%__MODULE__{range_start: start, range_end: stop}, ip) do
    ip_to_int(ip) in ip_to_int(start)..ip_to_int(stop)
  end

  @doc "Whether `ip` is on the pool's subnet (its range may be only part of it)."
  @spec same_subnet?(t(), ip()) :: boolean()
  def same_subnet?(%__MODULE__{range_start: start, subnet_mask: mask}, ip) do
    m = ip_to_int(mask)
    (ip_to_int(ip) &&& m) == (ip_to_int(start) &&& m)
  end

  defp ip_to_int({a, b, c, d}), do: a * 16_777_216 + b * 65_536 + c * 256 + d

  defp int_to_ip(n) do
    {n >>> 24 &&& 255, n >>> 16 &&& 255, n >>> 8 &&& 255, n &&& 255}
  end
end
