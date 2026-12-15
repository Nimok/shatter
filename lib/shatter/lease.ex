defmodule Shatter.Lease do
  @moduledoc false

  # `state` is set directly by `Shatter.Allocator`, whose moduledoc says how
  # each state holds (or does not hold) its IP. `:declined` marks an address a
  # client reported in use on the network (DHCPDECLINE).
  @enforce_keys [:ip, :mac, :expires_at, :state]
  defstruct [
    :ip,
    :mac,
    :expires_at,
    :state,
    :hostname,
    :client_id,
    :requested_options,
    :granted_by_node
  ]

  @type t :: %__MODULE__{}
  @type state :: :offered | :bound | :expired | :declined

  # `expires_at` is the source of truth for whether a lease still holds its IP;
  # the `:expired` state is only an explicit marker on top of that.
  @spec active?(t(), DateTime.t()) :: boolean()
  def active?(%__MODULE__{state: state, expires_at: expires_at}, now) do
    state in [:offered, :bound] and DateTime.compare(expires_at, now) == :gt
  end
end
