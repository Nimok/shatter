defmodule Shatter.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Every log line names the node it came from (see config :logger).
    :logger.update_primary_config(%{metadata: %{node: node()}})

    children = [
      Shatter.Cluster,
      {Shatter.Cluster.NodeMonitor, name: Shatter.Cluster.NodeMonitor},
      {Shatter.Store, name: Shatter.Store},
      {Shatter.Cluster.Healer, name: Shatter.Cluster.Healer},
      {Shatter.NetworkSupervisor, name: Shatter.NetworkSupervisor},
      {Shatter.LeaseSupervisor, name: Shatter.LeaseSupervisor},
      {Shatter.APISupervisor, name: Shatter.APISupervisor}
    ]

    opts = [strategy: :one_for_one, name: Shatter.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
