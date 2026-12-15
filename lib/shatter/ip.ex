defmodule Shatter.IP do
  @moduledoc false

  import Bitwise

  @type t :: {0..255, 0..255, 0..255, 0..255}

  @doc "The IPv4 address as a 32-bit integer."
  @spec to_int(t()) :: non_neg_integer()
  def to_int({a, b, c, d}), do: a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d

  @doc "The IPv4 address of a 32-bit integer (the inverse of `to_int/1`)."
  @spec from_int(non_neg_integer()) :: t()
  def from_int(n), do: {n >>> 24 &&& 255, n >>> 16 &&& 255, n >>> 8 &&& 255, n &&& 255}

  @doc "Whether `a` and `b` are on the same subnet under `mask`."
  @spec same_subnet?(t(), t(), t()) :: boolean()
  def same_subnet?(a, b, mask) do
    m = to_int(mask)
    (to_int(a) &&& m) == (to_int(b) &&& m)
  end
end
