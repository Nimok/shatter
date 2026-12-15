import Config

# Per-node settings from the environment, so several nodes can run from one
# checkout (or one release) on one machine. Each variable is optional; unset
# ones keep the values from config/<env>.exs. Tests use config/test.exs only.
#
#   SHATTER_DHCP_PORT            UDP port for DHCP (dev default 6767)
#   SHATTER_HTTP_PORT            HTTP API port (default 4000)
#   SHATTER_DHCP_SERVER_IP       server identifier (option 54) sent to clients;
#                                auto-detected from the first non-loopback
#                                interface when unset
#   SHATTER_MNESIA_DIR           Mnesia directory (default: Mnesia.<node> in the
#                                working directory, which already differs per node name)
#   SHATTER_CLUSTER_STRATEGY     gossip (default) | epmd | none
#   SHATTER_CLUSTER_HOSTS        comma-separated node names for epmd, e.g.
#                                a@127.0.0.1,b@127.0.0.1 (implies epmd)
#   SHATTER_FORMATION_WINDOW_MS  how long a fresh node looks for peers before it
#                                creates the tables itself (default 5000)
if config_env() != :test do
  env_int = fn name ->
    case System.get_env(name) do
      nil -> nil
      value -> String.to_integer(String.trim(value))
    end
  end

  if port = env_int.("SHATTER_DHCP_PORT"), do: config(:shatter, :dhcp_port, port)
  if port = env_int.("SHATTER_HTTP_PORT"), do: config(:shatter, :http_port, port)

  if ip = System.get_env("SHATTER_DHCP_SERVER_IP") do
    {:ok, addr} = :inet.parse_ipv4strict_address(String.to_charlist(String.trim(ip)))
    config :shatter, :dhcp_server_ip, addr
  end

  if dir = System.get_env("SHATTER_MNESIA_DIR"), do: config(:mnesia, dir: String.to_charlist(dir))

  if window = env_int.("SHATTER_FORMATION_WINDOW_MS"),
    do: config(:shatter, Shatter.Store, formation_window_ms: window)

  hosts =
    (System.get_env("SHATTER_CLUSTER_HOSTS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> String.to_atom()))

  strategy =
    System.get_env("SHATTER_CLUSTER_STRATEGY") || if(hosts != [], do: "epmd", else: "gossip")

  topologies =
    case strategy do
      "gossip" ->
        gossip =
          case System.get_env("SHATTER_GOSSIP_IF") do
            nil -> []
            ip -> [multicast_if: String.trim(ip)]
          end

        [shatter: [strategy: Cluster.Strategy.Gossip, config: gossip]]

      "epmd" when hosts != [] ->
        # timeout: retry the connections every 5 s, so nodes find each other
        # again after a partition heals.
        [shatter: [strategy: Cluster.Strategy.Epmd, config: [hosts: hosts, timeout: 5_000]]]

      "epmd" ->
        raise "SHATTER_CLUSTER_STRATEGY=epmd needs SHATTER_CLUSTER_HOSTS"

      "none" ->
        []

      other ->
        raise "unknown SHATTER_CLUSTER_STRATEGY #{inspect(other)}: use gossip, epmd or none"
    end

  config :libcluster, topologies: topologies
end
