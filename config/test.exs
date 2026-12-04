import Config

config :shatter, Shatter.Store, table_type: :ram_copies
# Keep the application's own reaper from sweeping mid-test (other tests insert
# leases with past expires_at); reaper tests start their own instances.
config :shatter, Shatter.LeaseReaper, interval_ms: :timer.hours(24)
config :shatter, :dhcp_port, 0
config :shatter, :dhcp_handler_timeout, 1_000
config :shatter, :http_port, 0
# No node discovery in tests (the test node is unnamed anyway).
config :libcluster, topologies: []
