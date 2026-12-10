defmodule Shatter.PoolTest do
  use ExUnit.Case, async: true

  alias Shatter.Pool

  defp small_pool do
    %Pool{
      id: "test-pool",
      range_start: {10, 0, 0, 1},
      range_end: {10, 0, 0, 3},
      subnet_mask: {255, 255, 255, 0},
      gateway: {10, 0, 0, 254},
      dns_servers: [{8, 8, 8, 8}],
      lease_duration_seconds: 86_400
    }
  end

  test "ip_range enumerates all IPs in a small range" do
    assert Pool.ip_range(small_pool()) == [
             {10, 0, 0, 1},
             {10, 0, 0, 2},
             {10, 0, 0, 3}
           ]
  end

  test "size and ip_at agree with ip_range" do
    pool = %{small_pool() | range_start: {10, 0, 0, 250}, range_end: {10, 0, 1, 5}}
    assert Pool.size(pool) == 12
    assert Enum.map(0..11, &Pool.ip_at(pool, &1)) == Pool.ip_range(pool)
  end

  test "contains? is true for IPs inside the range, inclusive" do
    assert Pool.contains?(small_pool(), {10, 0, 0, 1})
    assert Pool.contains?(small_pool(), {10, 0, 0, 3})
  end

  test "contains? is false for IPs outside the range" do
    refute Pool.contains?(small_pool(), {10, 0, 0, 4})
    refute Pool.contains?(small_pool(), {10, 0, 1, 2})
  end
end
