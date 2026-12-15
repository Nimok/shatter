defmodule Shatter.API.StatusIntegrationTest do
  # GET /status over real HTTP, around a DHCP exchange over UDP loopback.
  use ExUnit.Case, async: false

  alias Shatter.{DHCP.Packet, Pool, Store}
  alias Shatter.Network.{HandlerSupervisor, Listener}

  @pool %Pool{
    id: :status_integration_pool,
    range_start: {10, 0, 0, 100},
    range_end: {10, 0, 0, 110},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 0, 0, 1},
    dns_servers: [{1, 1, 1, 1}],
    lease_duration_seconds: 86_400,
    local: true
  }

  @mac <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x42>>

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)

    n = System.unique_integer([:positive])
    sup_name = :"status_handler_sup_#{n}"
    reg_name = :"status_handler_reg_#{n}"

    start_supervised!({Registry, keys: :unique, name: reg_name})
    start_supervised!({HandlerSupervisor, [name: sup_name]})

    listener =
      start_supervised!(
        {Listener,
         port: 0, reply_to_sender: true, handler_supervisor: sup_name, handler_registry: reg_name}
      )

    http =
      start_supervised!(
        {Bandit, plug: Shatter.API.Router, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, http_port}} = ThousandIsland.listener_info(http)

    {:ok, dhcp_port: Listener.port(listener), http_port: http_port}
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp get_status(http_port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, http_port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET /status HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
      )

    response = recv_all(socket, "")
    :gen_tcp.close(socket)

    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    assert head =~ ~r{\AHTTP/1.1 200 }
    Jason.decode!(body)
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp send_dhcp(client, port, mac, xid, options) do
    pkt =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 6,
        hops: 0,
        xid: xid,
        secs: 0,
        flags: 0,
        ciaddr: {0, 0, 0, 0},
        yiaddr: {0, 0, 0, 0},
        siaddr: {0, 0, 0, 0},
        giaddr: {0, 0, 0, 0},
        chaddr: mac <> :binary.copy(<<0>>, 16 - byte_size(mac)),
        sname: "",
        file: "",
        options: options
      })

    :ok = :gen_udp.send(client, {127, 0, 0, 1}, port, pkt)
  end

  defp recv_packet(socket, timeout \\ 500) do
    receive do
      {:udp, ^socket, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        pkt
    after
      timeout -> flunk("no UDP packet received within #{timeout}ms")
    end
  end

  # ── Tests ──────────────────────────────────────────────────────────────────

  test "GET /status over HTTP has the single-node shape", %{http_port: http_port} do
    assert get_status(http_port) == %{
             "node" => Atom.to_string(node()),
             "cluster_nodes" => [],
             "lease_count" => 0,
             "pool_count" => 1,
             "mnesia_status" => "running",
             "leases_by_node" => %{},
             "pools" => [
               %{
                 "id" => "status_integration_pool",
                 "size" => 11,
                 "active" => 0,
                 "declined" => 0,
                 "utilization" => 0.0
               }
             ]
           }
  end

  test "lease_count increments after a successful DHCP exchange", %{
    dhcp_port: dhcp_port,
    http_port: http_port
  } do
    assert %{"lease_count" => 0} = get_status(http_port)

    {:ok, client} = :gen_udp.open(0, [:binary, active: true])
    xid = :rand.uniform(0xFFFFFFFF)

    send_dhcp(client, dhcp_port, @mac, xid, [{53, 1}])
    offer = recv_packet(client)
    assert {53, 2} in offer.options

    send_dhcp(client, dhcp_port, @mac, xid, [{53, 3}, {50, offer.yiaddr}])
    ack = recv_packet(client)
    assert {53, 5} in ack.options
    assert ack.yiaddr == offer.yiaddr

    :gen_udp.close(client)

    node_name = Atom.to_string(node())

    assert %{
             "lease_count" => 1,
             "mnesia_status" => "running",
             "leases_by_node" => %{^node_name => 1},
             "pools" => [%{"active" => 1, "size" => 11, "utilization" => 0.0909}]
           } = get_status(http_port)
  end
end
