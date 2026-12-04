import Config

# How often each node's Shatter.LeaseReaper deletes expired leases from Mnesia.
config :shatter, Shatter.LeaseReaper, interval_ms: 60_000

# Structured log metadata: `node` on every line, `mac` and `ip` on DHCP
# exchange lines (Shatter.Network.RequestHandler), `peer` on cluster
# membership lines (Shatter.Cluster.NodeMonitor).
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:node, :mac, :ip, :peer]

import_config "#{config_env()}.exs"
