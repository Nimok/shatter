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
  defstruct [:ip, :mac, :expires_at, :state, :hostname, :client_id, :requested_options, :granted_by_node]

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
end
