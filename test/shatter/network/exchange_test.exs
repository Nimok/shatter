defmodule Shatter.Network.ExchangeTest do
  @moduledoc """
  Over UDP loopback: one exchange per client. A DISCOVER with a new xid from a
  client that already has an exchange on this node supersedes that exchange
  instead of starting a second one beside it.
  """
  use ExUnit.Case, async: false

  import Shatter.Test.Wait, only: [await_exit: 2, eventually: 1]

  alias Shatter.Network.{HandlerSupervisor, Listener}
  alias Shatter.{DHCP.Packet, Lease, Pool, Store}

  @server_ip {10, 0, 0, 2}
  @timeout 600

  @pool %Pool{
    id: :exchange_pool,
    range_start: {10, 0, 0, 100},
    range_end: {10, 0, 0, 199},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 0, 0, 1},
    dns_servers: [{1, 1, 1, 1}],
    lease_duration_seconds: 86_400,
    local: true
  }

  @mac <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x07>>
  @zero {0, 0, 0, 0}

  @discover 1
  @offer 2
  @request 3
  @ack 5

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok = Store.insert_pool(@pool)

    n = System.unique_integer([:positive])
    sup = :"handler_sup_#{n}"
    reg = :"handler_reg_#{n}"

    start_supervised!({Registry, keys: :unique, name: reg})
    start_supervised!({HandlerSupervisor, [name: sup]})

    listener =
      start_supervised!(
        {Listener,
         port: 0,
         reply_to_sender: true,
         handler_supervisor: sup,
         handler_registry: reg,
         server_ip: @server_ip,
         handler_timeout: @timeout}
      )

    {:ok, client} = :gen_udp.open(0, [:binary, active: true])
    on_exit(fn -> :gen_udp.close(client) end)

    {:ok, port: Listener.port(listener), client: client, sup: sup, reg: reg}
  end

  defp send_msg(ctx, type, xid, options \\ []) do
    pkt =
      Packet.serialize(%{
        op: 1,
        htype: 1,
        hlen: 6,
        hops: 0,
        xid: xid,
        secs: 0,
        flags: 0,
        ciaddr: @zero,
        yiaddr: @zero,
        siaddr: @zero,
        giaddr: @zero,
        chaddr: @mac <> :binary.copy(<<0>>, 10),
        sname: "",
        file: "",
        options: [{53, type} | options]
      })

    :ok = :gen_udp.send(ctx.client, {127, 0, 0, 1}, ctx.port, pkt)
  end

  defp recv(%{client: client}, timeout \\ 1_000) do
    receive do
      {:udp, ^client, _ip, _port, data} ->
        {:ok, pkt} = Packet.parse(data)
        pkt
    after
      timeout -> flunk("no UDP packet received within #{timeout}ms")
    end
  end

  defp type(pkt), do: pkt.options |> List.keyfind(53, 0) |> elem(1)

  defp mac_records, do: :mnesia.dirty_index_read(:leases, @mac, :mac)

  defp handlers(ctx), do: DynamicSupervisor.count_children(ctx.sup).active

  test "concurrent DISCOVERs for one MAC with different xids get one exchange, one lease record, and one address in every OFFER",
       ctx do
    xids = Enum.to_list(1001..1030)
    Enum.each(xids, &send_msg(ctx, @discover, &1))

    offers = for _ <- xids, do: recv(ctx)

    assert Enum.all?(offers, &(type(&1) == @offer))
    assert offers |> Enum.map(& &1.xid) |> Enum.sort() == xids
    assert [ip] = offers |> Enum.map(& &1.yiaddr) |> Enum.uniq()
    assert [{:leases, ^ip, @mac, _, :offered, _, _, _, _}] = mac_records()
    assert handlers(ctx) == 1
    assert [{_pid, 1030}] = Registry.lookup(ctx.reg, @mac)
  end

  test "a retransmitted DISCOVER (same xid) gets the same OFFER again from the same exchange",
       ctx do
    send_msg(ctx, @discover, 7)
    first = recv(ctx)
    [{pid, 7}] = Registry.lookup(ctx.reg, @mac)

    send_msg(ctx, @discover, 7)
    again = recv(ctx)

    assert {again.xid, again.yiaddr} == {7, first.yiaddr}
    assert [{^pid, 7}] = Registry.lookup(ctx.reg, @mac)
  end

  test "a superseded exchange's timeout does not withdraw the offer; the newer exchange's own timeout does",
       ctx do
    send_msg(ctx, @discover, 1)
    %{yiaddr: ip} = recv(ctx)
    # Deliberate: the second DISCOVER comes halfway through the first's timeout.
    Process.sleep(div(@timeout, 2))

    send_msg(ctx, @discover, 2)
    assert %{xid: 2, yiaddr: ^ip} = recv(ctx)
    assert [{handler, 2}] = Registry.lookup(ctx.reg, @mac)

    # Deliberate: past the first exchange's timeout, before the second's; the
    # point is that nothing happens at the first one's.
    Process.sleep(div(@timeout, 2) + 150)
    assert [{:leases, ^ip, @mac, _, :offered, _, _, _, _}] = mac_records()

    # The newer exchange ends unanswered: its offer is withdrawn.
    assert await_exit(handler, @timeout) == :normal
    assert mac_records() == []
    assert eventually(fn -> handlers(ctx) == 0 end)
  end

  test "a REQUEST for a superseded exchange is answered as one with no exchange waiting, and the newer exchange goes on",
       ctx do
    send_msg(ctx, @discover, 1)
    %{yiaddr: ip} = recv(ctx)
    send_msg(ctx, @discover, 2)
    assert %{xid: 2, yiaddr: ^ip} = recv(ctx)

    send_msg(ctx, @request, 1, [{50, ip}, {54, @server_ip}])
    ack = recv(ctx)
    assert {type(ack), ack.xid, ack.yiaddr} == {@ack, 1, ip}
    assert [{:leases, ^ip, @mac, _, :bound, _, _, _, _}] = mac_records()

    # The exchange for xid 2 still owns the client and answers its REQUEST.
    assert [{_pid, 2}] = Registry.lookup(ctx.reg, @mac)
    send_msg(ctx, @request, 2, [{50, ip}, {54, @server_ip}])
    ack = recv(ctx)
    assert {type(ack), ack.xid, ack.yiaddr} == {@ack, 2, ip}

    assert [%Lease{mac: @mac, state: :bound}] =
             Enum.filter(elem(Store.list_leases(), 1), &(&1.mac == @mac))
  end
end
