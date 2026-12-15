defmodule Shatter.DHCP.Options do
  @moduledoc false

  @magic_cookie <<99, 130, 83, 99>>

  # Codes whose value parse/1 decodes from its usual wire form, and serialize/1
  # encodes back: one IPv4 address, a list of them, a 32-bit time in seconds
  # (lease, renewal T1, rebinding T2).
  @ips [1, 50, 54]
  @ip_lists [3, 6]
  @times [51, 58, 59]

  @spec parse(binary()) :: {:ok, list()} | {:error, atom()}
  def parse(<<@magic_cookie, rest::binary>>), do: do_parse(rest, [])
  def parse(_), do: {:error, :invalid_magic_cookie}

  @doc """
  Encodes `options` (as `parse/1` returns them) after the magic cookie, and
  ends them with End (255). A binary value is written as-is for any code.
  Raises `ArgumentError`, naming the code, for a value it cannot encode.
  """
  @spec serialize(list()) :: binary()
  def serialize(options) do
    IO.iodata_to_binary([@magic_cookie | Enum.map(options, &encode/1)] ++ [<<255>>])
  end

  defp do_parse(<<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp do_parse(<<255, _::binary>>, acc), do: {:ok, Enum.reverse(acc)}
  defp do_parse(<<0, rest::binary>>, acc), do: do_parse(rest, acc)

  defp do_parse(<<type, len, value::binary-size(len), rest::binary>>, acc) do
    case decode(type, value) do
      {:ok, decoded} -> do_parse(rest, [{type, decoded} | acc])
      {:error, _} = err -> err
    end
  end

  defp do_parse(_, _), do: {:error, :truncated}

  defp decode(code, <<a, b, c, d>>) when code in @ips, do: {:ok, {a, b, c, d}}
  defp decode(code, ips) when code in @ip_lists, do: decode_ips(ips)
  defp decode(code, <<t::32>>) when code in @times, do: {:ok, t}
  defp decode(53, <<t>>), do: {:ok, t}
  defp decode(55, v), do: {:ok, :binary.bin_to_list(v)}
  # Anything else, including a known code with a length that doesn't fit its
  # type, stays a raw binary.
  defp decode(_, v), do: {:ok, v}

  defp decode_ips(bin), do: decode_ips(bin, [])
  defp decode_ips(<<a, b, c, d, rest::binary>>, acc), do: decode_ips(rest, [{a, b, c, d} | acc])
  defp decode_ips(<<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp decode_ips(_, _), do: {:error, :invalid_ip_list_length}

  # A binary is written back as-is whatever the code: that is how parse/1
  # returns unknown options, and known ones whose length doesn't fit their type.
  defp encode({code, v}) when code in 1..254 and is_binary(v) and byte_size(v) <= 255,
    do: <<code, byte_size(v)>> <> v

  defp encode({code, {_, _, _, _} = ip}) when code in @ips, do: <<code, 4>> <> ip_bin(code, ip)
  defp encode({code, ips}) when code in @ip_lists and is_list(ips), do: encode_ip_list(code, ips)

  defp encode({code, t}) when code in @times and is_integer(t) and t in 0..0xFFFFFFFF,
    do: <<code, 4, t::32>>

  defp encode({53, t}) when is_integer(t) and t in 0..255, do: <<53, 1, t>>

  defp encode({55, codes}) when is_list(codes) and length(codes) <= 255 do
    if Enum.all?(codes, &(is_integer(&1) and &1 in 0..255)),
      do: <<55, length(codes)>> <> :binary.list_to_bin(codes),
      else: cannot_encode(55, codes)
  end

  defp encode({code, v}), do: cannot_encode(code, v)

  defp encode_ip_list(code, ips) do
    ip_bin = IO.iodata_to_binary(Enum.map(ips, &ip_bin(code, &1)))
    if byte_size(ip_bin) > 255, do: cannot_encode(code, ips)
    <<code, byte_size(ip_bin)>> <> ip_bin
  end

  defp ip_bin(_code, {a, b, c, d})
       when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
       do: <<a, b, c, d>>

  defp ip_bin(code, ip), do: cannot_encode(code, ip)

  defp cannot_encode(code, v),
    do: raise(ArgumentError, "cannot encode DHCP option #{code}: #{inspect(v, limit: 8)}")
end
