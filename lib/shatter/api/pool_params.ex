defmodule Shatter.API.PoolParams do
  @moduledoc """
  Validates a decoded `POST /pools` JSON body and turns it into a `Shatter.Pool`.

  Errors are returned as a map of field name to a human-readable message, so the
  caller can report every problem at once rather than one per request.
  """

  import Bitwise

  alias Shatter.Pool

  @ip_fields ~w(range_start range_end subnet_mask gateway)
  @required @ip_fields ++ ~w(dns_servers lease_duration_seconds)
  @optional ~w(local)

  @type errors :: %{optional(String.t()) => String.t()}

  # Option 51 is 32 bits on the wire.
  @max_lease_seconds 0xFFFFFFFF
  # Option 6 has a one-byte length (63 addresses at most); 8 keeps replies
  # well inside the 576-byte minimum every client must accept.
  @max_dns_servers 8
  # Allocation walks the range; keep it to a /16.
  @max_range_size 65_536

  @spec to_pool(map(), term()) :: {:ok, Pool.t()} | {:error, errors()}
  def to_pool(params, id) when is_map(params) do
    {fields, errors} =
      Enum.reduce(@required ++ @optional, {%{}, unknown_field_errors(params)}, fn key,
                                                                                  {fields, errors} ->
        case field(key, Map.fetch(params, key)) do
          {:ok, value} -> {Map.put(fields, key, value), errors}
          {:error, message} -> {fields, Map.put(errors, key, message)}
        end
      end)

    case Map.merge(errors, cross_field_errors(fields)) do
      errors when map_size(errors) > 0 ->
        {:error, errors}

      _ ->
        {:ok,
         %Pool{
           id: id,
           range_start: fields["range_start"],
           range_end: fields["range_end"],
           subnet_mask: fields["subnet_mask"],
           gateway: fields["gateway"],
           dns_servers: fields["dns_servers"],
           lease_duration_seconds: fields["lease_duration_seconds"],
           local: fields["local"]
         }}
    end
  end

  # ── Per-field rules ────────────────────────────────────────────────────────

  defp field("local", :error), do: {:ok, false}
  defp field("local", {:ok, value}) when is_boolean(value), do: {:ok, value}
  defp field("local", {:ok, _}), do: {:error, "must be a boolean"}

  defp field(_key, :error), do: {:error, "is required"}

  defp field("subnet_mask", {:ok, value}) do
    with {:ok, mask} <- parse_ip(value) do
      if contiguous_mask?(mask),
        do: {:ok, mask},
        else: {:error, "must be a contiguous, non-zero subnet mask"}
    end
  end

  defp field(key, {:ok, value}) when key in @ip_fields, do: parse_ip(value)

  defp field("dns_servers", {:ok, values})
       when is_list(values) and length(values) > @max_dns_servers,
       do: {:error, "must list at most #{@max_dns_servers} servers"}

  defp field("dns_servers", {:ok, [_ | _] = values}) do
    parsed = Enum.map(values, &parse_ip/1)

    if Enum.all?(parsed, &match?({:ok, _}, &1)),
      do: {:ok, Enum.map(parsed, fn {:ok, ip} -> ip end)},
      else: {:error, "must contain only IPv4 address strings"}
  end

  defp field("dns_servers", {:ok, _}),
    do: {:error, "must be a non-empty list of IPv4 address strings"}

  defp field("lease_duration_seconds", {:ok, value})
       when is_integer(value) and value > @max_lease_seconds,
       do: {:error, "must be at most #{@max_lease_seconds} (DHCP option 51 is 32 bits)"}

  defp field("lease_duration_seconds", {:ok, value}) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp field("lease_duration_seconds", {:ok, _}), do: {:error, "must be a positive integer"}

  defp unknown_field_errors(params) do
    for key <- Map.keys(params),
        key not in (@required ++ @optional),
        into: %{},
        do: {key, "is not a known field"}
  end

  # ── Rules spanning several fields (only checked once those fields are valid) ──

  defp cross_field_errors(%{
         "range_start" => rs,
         "range_end" => re,
         "subnet_mask" => mask,
         "gateway" => gw
       }) do
    {first, last, m} = {ip_to_int(rs), ip_to_int(re), ip_to_int(mask)}
    network = first &&& m
    broadcast = network ||| (bnot(m) &&& 0xFFFFFFFF)
    # /31 and /32 have no network or broadcast address to protect (RFC 3021).
    host_bits? = m < 0xFFFFFFFE

    %{}
    |> put_if(first > last, "range_start", "must not be greater than range_end")
    |> put_if(not same_subnet?(rs, gw, mask), "range_start", "must be in the gateway's subnet")
    |> put_if(not same_subnet?(re, gw, mask), "range_end", "must be in the gateway's subnet")
    |> put_if(
      first <= last and last - first + 1 > @max_range_size,
      "range_end",
      "range must hold at most #{@max_range_size} addresses"
    )
    |> put_if(
      host_bits? and first <= network and network <= last,
      "range_start",
      "range must not include the subnet's network address"
    )
    |> put_if(
      host_bits? and first <= broadcast and broadcast <= last,
      "range_end",
      "range must not include the subnet's broadcast address"
    )
    |> put_if(
      first <= ip_to_int(gw) and ip_to_int(gw) <= last,
      "gateway",
      "must not be inside the range"
    )
  end

  defp cross_field_errors(_fields), do: %{}

  defp put_if(errors, true, key, message), do: Map.put_new(errors, key, message)
  defp put_if(errors, false, _key, _message), do: errors

  # ── IPv4 helpers ───────────────────────────────────────────────────────────

  defp parse_ip(value) when is_binary(value) do
    case :inet.parse_ipv4strict_address(String.to_charlist(value)) do
      {:ok, ip} -> {:ok, ip}
      {:error, _} -> {:error, "must be a dotted-quad IPv4 address string"}
    end
  end

  defp parse_ip(_value), do: {:error, "must be a dotted-quad IPv4 address string"}

  # A mask is contiguous when its host part (the inverted mask) is 2^n - 1.
  defp contiguous_mask?(mask) do
    m = ip_to_int(mask)
    host = bnot(m) &&& 0xFFFFFFFF
    m != 0 and (host &&& host + 1) == 0
  end

  defp same_subnet?(a, b, mask) do
    m = ip_to_int(mask)
    (ip_to_int(a) &&& m) == (ip_to_int(b) &&& m)
  end

  defp ip_to_int({a, b, c, d}), do: a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d
end
