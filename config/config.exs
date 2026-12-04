import Config

# How often each node's Shatter.LeaseReaper deletes expired leases from Mnesia.
config :shatter, Shatter.LeaseReaper, interval_ms: 60_000

import_config "#{config_env()}.exs"
