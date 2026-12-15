defmodule Shatter.Test.Peer do
  @moduledoc """
  Starts real Shatter nodes for the multi-node tests, with OTP's `:peer`.

  The test node itself stays unnamed (the rest of the suite relies on that),
  so the peers are controlled over their standard I/O (`connection:
  :standard_io`) rather than over distribution. The peers are named
  (`<prefix>_n1@127.0.0.1`, ...) and distributed among themselves, each with
  its own Mnesia directory and `disc_copies`, like a real deployment. Only
  remote calls by module, function and arguments work: closures defined in a
  test module do not exist on a peer. Helpers meant to run on a peer live in
  `Shatter.Test.OnPeer`.
  """

  @cookie ~c"shatter_cluster_test"

  defstruct [:pid, :node, :dir]

  @doc "Starts a peer named `<prefix>_<name>@127.0.0.1` with Shatter's code and test settings, but not the application."
  def start(prefix, name, base_dir) do
    node_name = :"#{prefix}_#{name}"
    dir = Path.join(base_dir, Atom.to_string(name))

    paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])

    {:ok, pid, node} =
      :peer.start(%{
        name: node_name,
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [
          ~c"-setcookie",
          @cookie,
          ~c"-kernel",
          ~c"prevent_overlapping_partitions",
          ~c"false" | paths
        ]
      })

    peer = %__MODULE__{pid: pid, node: node, dir: dir}
    :ok = call(peer, Shatter.Test.OnPeer, :configure, [dir])
    peer
  end

  @doc "Starts the Shatter application on `peer` (blocks until its store is ready)."
  def start_app(peer),
    do: {:ok, _} = call(peer, Application, :ensure_all_started, [:shatter], 60_000)

  def call(%__MODULE__{pid: pid}, m, f, a, timeout \\ 30_000),
    do: :peer.call(pid, m, f, a, timeout)

  @doc "Stops the peer's VM: to the other nodes it looks like the node went down."
  def stop(%__MODULE__{pid: pid}) do
    :peer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  @doc "Polls `fun` (a 0-arity closure run on the test node) until it returns a truthy value."
  def eventually(fun, timeout \\ 20_000, interval \\ 100) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline, interval)
  end

  defp do_eventually(fun, deadline, interval) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline do
          raise ExUnit.AssertionError,
            message: "condition not met in time; last value: #{inspect(falsy)}"
        else
          Process.sleep(interval)
          do_eventually(fun, deadline, interval)
        end

      value ->
        value
    end
  end
end

defmodule Shatter.Test.OnPeer do
  @moduledoc "Functions the multi-node tests run on a peer (see `Shatter.Test.Peer`)."

  alias Shatter.{Allocator, Pool, Store}

  @pool %Pool{
    id: :cluster_test_pool,
    range_start: {10, 9, 0, 10},
    range_end: {10, 9, 0, 250},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 9, 0, 1},
    dns_servers: [{10, 9, 0, 1}],
    lease_duration_seconds: 3600,
    local: true
  }

  def configure(dir) do
    :ok = Application.load(:mnesia)
    :ok = Application.load(:shatter)
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))
    Application.put_env(:libcluster, :topologies, [])
    Application.put_env(:shatter, :dhcp_port, 0)
    Application.put_env(:shatter, :http_port, 0)

    Application.put_env(:shatter, Shatter.Store,
      formation_window_ms: 1_000,
      force_load_after_ms: 10_000
    )

    Application.put_env(:shatter, Shatter.LeaseReaper, interval_ms: :timer.hours(24))
    Application.put_env(:shatter, Shatter.Cluster.Healer, interval_ms: 200)
    Logger.configure(level: :error)
    :ok
  end

  def connect(nodes), do: Enum.map(nodes, &Node.connect/1)

  @doc "Cuts this node off from `nodes`: a cookie they will not accept stops any reconnect, then the connections are dropped."
  def partition_from(nodes) do
    for node <- nodes do
      :erlang.set_cookie(node, :partitioned)
      :erlang.disconnect_node(node)
    end

    :ok
  end

  def heal_with(nodes) do
    for node <- nodes, do: :erlang.set_cookie(node, :erlang.get_cookie())
    :ok
  end

  def table_info(key) do
    for table <- [:leases, :pools], into: %{}, do: {table, :mnesia.table_info(table, key)}
  end

  def insert_pool, do: Store.insert_pool(@pool)

  def allocate(mac), do: Allocator.allocate(mac, @pool)

  @doc """
  Allocates for every MAC in `macs` at once, one process each, starting at
  `start_at` (`System.os_time(:millisecond)`; the peers share the host's
  clock), so several nodes can be made to allocate for the same MACs together.
  Returns `[{mac, result}]`.
  """
  def allocate_together(macs, start_at) do
    Process.sleep(max(start_at - System.os_time(:millisecond), 0))

    macs
    |> Enum.map(&Task.async(fn -> {&1, Allocator.allocate(&1, @pool)} end))
    |> Task.await_many(30_000)
  end

  @doc "`GET /status` through the router on this node: `{http_status, decoded_body}`."
  def get_status do
    conn = Plug.Test.conn(:get, "/status") |> Shatter.API.Router.call(Shatter.API.Router.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # Returns the error instead of crashing while the tables are being
  # (re)loaded, e.g. just after a partition heals, so `eventually` retries.
  def lease_macs do
    case Store.list_leases() do
      {:ok, leases} -> leases |> Enum.map(& &1.mac) |> Enum.sort()
      error -> error
    end
  end

  @doc "Starts collecting Shatter telemetry events on this node (see `telemetry_events/0`)."
  def capture_telemetry do
    {:ok, _} = Agent.start(fn -> [] end, name: __MODULE__.Events)

    :telemetry.attach_many(
      {__MODULE__, :capture},
      Shatter.Telemetry.events(),
      &__MODULE__.handle_event/4,
      nil
    )
  end

  def handle_event(event, _measurements, metadata, _config),
    do: Agent.update(__MODULE__.Events, &[{event, metadata} | &1])

  def telemetry_events, do: __MODULE__.Events |> Agent.get(& &1) |> Enum.reverse()
end
