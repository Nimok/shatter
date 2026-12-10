defmodule Shatter.Lease do
  @moduledoc false

  # `:declined` marks an address a client reported in use on the network
  # (DHCPDECLINE); see `Shatter.Allocator` for how each state holds its IP.
  @valid_transitions %{
    offered: [:bound, :expired, :declined],
    bound: [:expired, :declined],
    expired: [],
    declined: []
  }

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

  @spec transition(t(), state()) :: {:ok, t()} | {:error, :invalid_transition}
  def transition(%__MODULE__{state: from} = lease, to) do
    if to in Map.get(@valid_transitions, from, []) do
      {:ok, %{lease | state: to}}
    else
      {:error, :invalid_transition}
    end
  end

  # `expires_at` is the source of truth for whether a lease still holds its IP;
  # the `:expired` state is only an explicit marker on top of that.
  @spec active?(t(), DateTime.t()) :: boolean()
  def active?(%__MODULE__{state: state, expires_at: expires_at}, now) do
    state in [:offered, :bound] and DateTime.compare(expires_at, now) == :gt
  end
end
