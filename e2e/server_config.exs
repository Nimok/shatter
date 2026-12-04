# Replaces config/dev.exs inside the e2e server container (never on the host):
# real DHCP clients only talk to port 67.
import Config

config :shatter, :dhcp_port, 67
config :shatter, :http_port, 4000
