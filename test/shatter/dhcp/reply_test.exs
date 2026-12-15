defmodule Shatter.DHCP.ReplyTest do
  use ExUnit.Case, async: true

  alias Shatter.DHCP.{Packet, Reply}

  @zero {0, 0, 0, 0}
  @bcast {255, 255, 255, 255}
  @server {10, 0, 0, 2}

  defp request(fields),
    do:
      Map.merge(
        %{
          op: 1,
          htype: 1,
          hlen: 6,
          xid: 1,
          flags: 0,
          ciaddr: @zero,
          giaddr: @zero,
          chaddr: <<1, 2, 3, 4, 5, 6>>,
          options: []
        },
        Map.new(fields)
      )

  @ack %{options: [{53, 5}]}

  @pool %Shatter.Pool{
    id: :p,
    range_start: {10, 1, 0, 10},
    range_end: {10, 1, 0, 20},
    subnet_mask: {255, 255, 255, 0},
    gateway: {10, 1, 0, 1},
    dns_servers: [{1, 1, 1, 1}],
    lease_duration_seconds: 60
  }

  @lease %Shatter.Lease{
    ip: {10, 1, 0, 10},
    mac: <<1, 2, 3, 4, 5, 6>>,
    state: :offered,
    expires_at: ~U[2026-01-01 00:00:00Z]
  }

  # Every reply to `req`, by name.
  defp replies(req) do
    [
      offer: Reply.offer(req, @lease, @pool, @server),
      ack: Reply.ack(req, @lease, @pool, @server),
      inform_ack: Reply.inform_ack(req, @pool, @server),
      nak: Reply.nak(req, @server)
    ]
  end

  describe "destination/2 (RFC 2131 §4.1)" do
    test "a relayed message is answered to the relay on port 67, NAK included" do
      req = request(giaddr: {10, 1, 0, 1}, ciaddr: {10, 1, 0, 50})
      assert Reply.destination(req, @ack) == {{10, 1, 0, 1}, 67}
      assert Reply.destination(req, Reply.nak(req, @server)) == {{10, 1, 0, 1}, 67}
    end

    test "the ACK to a relayed INFORM goes straight to ciaddr:68 (§4.3.5), not to the relay" do
      req = request(giaddr: {10, 1, 0, 1}, ciaddr: {10, 1, 0, 50})

      pool = %Shatter.Pool{
        id: :p,
        range_start: {10, 1, 0, 10},
        range_end: {10, 1, 0, 20},
        subnet_mask: {255, 255, 255, 0},
        gateway: {10, 1, 0, 1},
        dns_servers: [{1, 1, 1, 1}],
        lease_duration_seconds: 60
      }

      assert Reply.destination(req, Reply.inform_ack(req, pool, @server)) == {{10, 1, 0, 50}, 68}
    end

    test "a NAK without a relay is always broadcast" do
      req = request(ciaddr: {10, 0, 0, 50})
      assert Reply.destination(req, Reply.nak(req, @server)) == {@bcast, 68}
    end

    test "a client with an address (RENEWING, REBINDING, INFORM) gets unicast to ciaddr:68" do
      req = request(ciaddr: {10, 0, 0, 50}, flags: 0x8000)
      assert Reply.destination(req, @ack) == {{10, 0, 0, 50}, 68}
    end

    test "a client without an address gets a broadcast" do
      req = request([])
      assert Reply.destination(req, @ack) == {@bcast, 68}
    end
  end

  test "a relayed NAK has the broadcast flag set" do
    nak = Reply.nak(request(giaddr: {10, 1, 0, 1}), @server)
    assert Bitwise.band(nak.flags, 0x8000) == 0x8000
  end

  describe "client identifier (option 61, RFC 6842 §3)" do
    test "is echoed unchanged in every reply when the client sent one" do
      id = <<1, 1, 2, 3, 4, 5, 6>>
      req = request(options: [{53, 1}, {61, id}, {12, "host"}])

      for {name, reply} <- replies(req) do
        assert List.keyfind(reply.options, 61, 0) == {61, id},
               "#{name}: #{inspect(reply.options)}"
      end
    end

    test "is left out when the client sent none" do
      for {name, reply} <- replies(request(options: [{53, 1}])) do
        refute List.keymember?(reply.options, 61, 0), "#{name}: #{inspect(reply.options)}"
      end
    end
  end

  describe "relay agent information (option 82, RFC 3046 §2.2)" do
    # Circuit ID "eth0/1", remote ID 6 bytes, and a sub-option code the server
    # knows nothing about: all of it must come back byte for byte.
    @agent_info <<1, 6, "eth0/1", 2, 6, 0xAA, 0xBB, 0xCC, 0, 0, 1, 99, 2, 0xDE, 0xAD>>

    test "is copied unchanged as the last option of every reply" do
      req =
        request(giaddr: {10, 1, 0, 1}, options: [{53, 3}, {82, @agent_info}, {61, <<1, 2>>}])

      for {name, reply} <- replies(req) do
        assert List.last(reply.options) == {82, @agent_info}, "#{name}: #{inspect(reply.options)}"
        assert Enum.count(reply.options, &match?({82, _}, &1)) == 1
      end
    end

    test "comes right before End on the wire" do
      req = request(giaddr: {10, 1, 0, 1}, options: [{53, 1}, {82, @agent_info}])

      for {name, reply} <- replies(req) do
        bin = Packet.serialize(reply)
        tail = <<82, byte_size(@agent_info)>> <> @agent_info <> <<255>>
        assert String.ends_with?(bin, tail), "#{name}"
      end
    end

    test "is left out when the message had none" do
      for {name, reply} <- replies(request(giaddr: {10, 1, 0, 1}, options: [{53, 1}])) do
        refute List.keymember?(reply.options, 82, 0), "#{name}: #{inspect(reply.options)}"
      end
    end
  end
end
