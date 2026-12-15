defmodule Shatter.DHCP.Reply do
  @moduledoc """
  Builds server replies (as `Shatter.DHCP.Packet` maps) to a client message,
  and works out where each one is sent (RFC 2131 §4.1).

  Every reply echoes the client identifier (option 61, RFC 6842 §3) and the
  relay agent information (option 82, RFC 3046 §2.2) of the message it
  answers, when that message has them. Option 82 is copied unchanged, as the
  raw binary `Shatter.DHCP.Options` parses it to, and is the reply's last
  option before End.
  """

  import Bitwise, only: [|||: 2]

  alias Shatter.{Lease, Pool}

  @offer 2
  @ack 5
  @nak 6
  @broadcast_flag 0x8000
  @zero {0, 0, 0, 0}
  @broadcast {255, 255, 255, 255}

  # Copied from the client's message into the reply, in this order, at the
  # end: client identifier (RFC 6842 §3), then relay agent information
  # (RFC 3046 §2.2), which SHOULD be the last option.
  @echoed [61, 82]

  @spec offer(map(), Lease.t(), Pool.t(), :inet.ip4_address()) :: map()
  def offer(request, %Lease{} = lease, %Pool{} = pool, server_ip) do
    %{
      base(request)
      | yiaddr: lease.ip,
        options: [{53, @offer} | lease_options(pool, server_ip)] ++ echoed(request)
    }
  end

  @doc "ACK granting `lease`; ciaddr is echoed (non-zero for RENEWING / REBINDING)."
  @spec ack(map(), Lease.t(), Pool.t(), :inet.ip4_address()) :: map()
  def ack(request, %Lease{} = lease, %Pool{} = pool, server_ip) do
    %{
      base(request)
      | ciaddr: request.ciaddr,
        yiaddr: lease.ip,
        options: [{53, @ack} | lease_options(pool, server_ip)] ++ echoed(request)
    }
  end

  @doc "ACK to a DHCPINFORM (§4.3.5): configuration only — yiaddr 0, no lease time."
  @spec inform_ack(map(), Pool.t(), :inet.ip4_address()) :: map()
  def inform_ack(request, %Pool{} = pool, server_ip) do
    %{
      base(request)
      | ciaddr: request.ciaddr,
        options: [{53, @ack} | config_options(pool)] ++ [{54, server_ip} | echoed(request)]
    }
  end

  # §4.3.2: a NAK going through a relay must have the broadcast bit set,
  # because the client has no usable address yet.
  @spec nak(map(), :inet.ip4_address()) :: map()
  def nak(request, server_ip) do
    flags = if request.giaddr == @zero, do: request.flags, else: request.flags ||| @broadcast_flag
    %{base(request) | flags: flags, options: [{53, @nak}, {54, server_ip} | echoed(request)]}
  end

  @doc """
  Where to send `reply` to `request` (§4.1): through the relay (giaddr:67) if
  there is one; a NAK otherwise always broadcast; else unicast to a client that
  already has an address (ciaddr:68); else broadcast, since the client cannot
  receive unicast before it has an address (and we cannot write its ARP entry).
  """
  @spec destination(map(), map()) :: {:inet.ip4_address(), :inet.port_number()}
  def destination(request, reply) do
    cond do
      # §4.3.5: the ACK to an INFORM goes straight to ciaddr, even when relayed —
      # a relay would forward a reply with yiaddr 0 nowhere useful.
      inform_ack?(reply) and request.ciaddr != @zero -> {request.ciaddr, 68}
      request.giaddr != @zero -> {request.giaddr, 67}
      List.keyfind(reply.options, 53, 0) == {53, @nak} -> {@broadcast, 68}
      request.ciaddr != @zero -> {request.ciaddr, 68}
      true -> {@broadcast, 68}
    end
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp inform_ack?(reply),
    do: List.keyfind(reply.options, 53, 0) == {53, @ack} and Map.get(reply, :yiaddr) == @zero

  defp base(request) do
    %{
      op: 2,
      htype: request.htype,
      hlen: request.hlen,
      hops: 0,
      xid: request.xid,
      secs: 0,
      flags: request.flags,
      ciaddr: @zero,
      yiaddr: @zero,
      siaddr: @zero,
      giaddr: request.giaddr,
      chaddr: request.chaddr,
      sname: "",
      file: "",
      options: []
    }
  end

  # The options in @echoed that the client sent, copied unchanged and in
  # that order, to go at the end of the reply.
  defp echoed(request) do
    @echoed |> Enum.map(&List.keyfind(request.options, &1, 0)) |> Enum.reject(&is_nil/1)
  end

  defp lease_options(pool, server_ip),
    do: config_options(pool) ++ [{51, pool.lease_duration_seconds}, {54, server_ip}]

  defp config_options(pool),
    do: [{1, pool.subnet_mask}, {3, [pool.gateway]}, {6, pool.dns_servers}]
end
