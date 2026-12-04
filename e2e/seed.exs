# Seeds the pools e2e/probe.py expects on the 10.77.0.0/24 docker network (see e2e/run.sh);
# the server then keeps running (mix run --no-halt).
# Short 30 s leases so expiry and renewal behaviour can be observed within the run.
pools = [
  %Shatter.Pool{
    id: :a_local,
    range_start: {10, 77, 0, 100},
    range_end: {10, 77, 0, 119},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 77, 0, 1},
    dns_servers: [{1, 1, 1, 1}, {8, 8, 8, 8}],
    lease_duration_seconds: 30,
    local: true
  },
  %Shatter.Pool{
    id: :relay,
    range_start: {10, 77, 0, 200},
    range_end: {10, 77, 0, 209},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 77, 0, 1},
    dns_servers: [{1, 1, 1, 1}],
    lease_duration_seconds: 30,
    local: false
  }
]

Enum.each(pools, fn pool -> :ok = Shatter.Store.insert_pool(pool) end)
IO.puts("SEEDED")
