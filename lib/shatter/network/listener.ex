defmodule Shatter.Network.Listener do
  @moduledoc """
  Receives DHCP packets on the UDP socket and routes each to a
  `Shatter.Network.RequestHandler`: an exchange in progress, or a new handler.

  Options: `:port`, `:handler_supervisor`, `:handler_registry`,
  `:handler_timeout`, `:server_ip`, and `:reply_to_sender`, which makes
  handlers send every reply back to the address and port the request came
  from instead of where RFC 2131 §4.1 says (`Shatter.DHCP.Reply.destination/2`).
  The test suite uses it to receive replies on a loopback socket; it is off by
  default and not configurable at runtime.
  """

  use GenServer

  require Logger

  alias Shatter.DHCP.Packet
  alias Shatter.Network.{HandlerRegistry, HandlerSupervisor, RequestHandler}

  @default_port 67

  def start_link(opts) do
    {port, opts} =
      Keyword.pop(opts, :port, Application.get_env(:shatter, :dhcp_port, @default_port))

    {handler_sup, opts} = Keyword.pop(opts, :handler_supervisor, HandlerSupervisor)
    {handler_reg, opts} = Keyword.pop(opts, :handler_registry, HandlerRegistry)
    {handler_timeout, opts} = Keyword.pop(opts, :handler_timeout, nil)
    {server_ip, opts} = Keyword.pop(opts, :server_ip, nil)
    {reply_to_sender, opts} = Keyword.pop(opts, :reply_to_sender, false)

    GenServer.start_link(
      __MODULE__,
      {port, handler_sup, handler_reg, handler_timeout, server_ip, reply_to_sender},
      opts
    )
  end

  @spec port(GenServer.server()) :: :inet.port_number()
  def port(server), do: GenServer.call(server, :port)

  @impl true
  def init({port, handler_sup, handler_reg, handler_timeout, server_ip, reply_to_sender}) do
    case :gen_udp.open(port, [:binary, active: :once, broadcast: true, reuseaddr: true]) do
      {:ok, socket} ->
        {:ok, actual_port} = :inet.port(socket)

        {:ok,
         %{
           socket: socket,
           port: actual_port,
           handler_supervisor: handler_sup,
           handler_registry: handler_reg,
           handler_timeout: handler_timeout,
           server_ip: server_ip || compute_server_ip(),
           reply_to_sender: reply_to_sender
         }}

      {:error, :eacces} ->
        Logger.error(
          "DHCP listener: permission denied on port #{port} — run as root or set config :shatter, :dhcp_port to a port > 1024"
        )

        {:stop, :eacces}

      {:error, :eaddrinuse} ->
        Logger.error("DHCP listener: port #{port} is already in use")
        {:stop, :eaddrinuse}

      {:error, reason} ->
        Logger.error(
          "DHCP listener: failed to open UDP socket on port #{port}: #{inspect(reason)}"
        )

        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:port, _from, state) do
    {:reply, state.port, state}
  end

  @impl true
  def handle_info({:udp, sock, client_ip, client_port, data}, state) do
    :inet.setopts(sock, active: :once)

    case Packet.parse(data) do
      {:ok, packet} -> dispatch(packet, {client_ip, client_port}, state)
      {:error, _} -> :ok
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ────────────────────────────────────────────────────────────────

  # A client has at most one exchange (see RequestHandler), registered under its
  # chaddr with the exchange's xid. Every DISCOVER from a client with an
  # exchange goes to it (a retransmission, or a new xid that supersedes it); a
  # REQUEST only if it carries the exchange's xid. Anything else a server acts
  # on — DISCOVER, REQUEST (renewal, reboot, or for a superseded exchange),
  # DECLINE, RELEASE, INFORM — gets a handler of its own.
  defp dispatch(packet, client, state) do
    type = Packet.message_type(packet)
    xid = packet.xid

    case type in RequestHandler.exchange_types() and
           Registry.lookup(state.handler_registry, RequestHandler.key(packet)) do
      [{pid, _}] when type == :discover -> RequestHandler.route(pid, packet)
      [{pid, ^xid}] when type == :request -> RequestHandler.route(pid, packet)
      _ -> if type in RequestHandler.handled_types(), do: start_handler(packet, client, state)
    end
  end

  defp start_handler(packet, client, state) do
    handler_opts =
      [
        socket: state.socket,
        client: client,
        packet: packet,
        handler_registry: state.handler_registry,
        server_ip: state.server_ip,
        reply_to_sender: state.reply_to_sender
      ] ++
        if state.handler_timeout, do: [timeout: state.handler_timeout], else: []

    case DynamicSupervisor.start_child(state.handler_supervisor, {RequestHandler, handler_opts}) do
      {:ok, _} ->
        :ok

      :ignore ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "DHCP listener: failed to start handler for xid #{packet.xid}: #{inspect(reason)}"
        )
    end
  end

  defp compute_server_ip do
    case Application.get_env(:shatter, :dhcp_server_ip) do
      nil -> detect_server_ip()
      ip -> ip
    end
  end

  defp detect_server_ip do
    ip =
      case :inet.getifaddrs() do
        {:ok, addrs} ->
          addrs
          |> Enum.flat_map(fn {_name, opts} -> Keyword.get_values(opts, :addr) end)
          |> Enum.find({0, 0, 0, 0}, fn
            {127, _, _, _} ->
              false

            {a, b, c, d}
            when is_integer(a) and is_integer(b) and is_integer(c) and is_integer(d) ->
              true

            _ ->
              false
          end)

        _ ->
          {0, 0, 0, 0}
      end

    if ip == {0, 0, 0, 0} do
      Logger.warning(
        "DHCP server: could not determine a non-loopback server IP for option 54. " <>
          "Set config :shatter, :dhcp_server_ip to a valid IPv4 address."
      )
    end

    ip
  end
end
