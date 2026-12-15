defmodule Shatter.LeaseReaper do
  @moduledoc """
  Periodically deletes reclaimable leases (past `expires_at`, or in state
  `:expired`) from Mnesia. One reaper runs on every node; concurrent sweeps are
  harmless because `Shatter.Store.delete_expired/1` re-checks each record inside
  its transaction.

  The interval comes from `config :shatter, Shatter.LeaseReaper, interval_ms: ...`
  (default 60 s) and can be overridden with the `:interval_ms` start option.
  The next sweep is scheduled only after the current one finishes, so a slow
  sweep never stacks up. A failed (aborted) sweep is logged as a warning and
  retried at the next interval; the leases it deleted before the abort are
  still reported.

  Each deleted lease emits `[:shatter, :lease, :expired]` (see `Shatter.Telemetry`).
  """

  use GenServer

  require Logger

  alias Shatter.{Lease, Store, Telemetry}

  @default_interval_ms 60_000

  @doc """
  Options: `:name`, `:interval_ms`, and `:delete_fun` (a 1-arity function taking
  `now` and returning like `Shatter.Store.delete_expired/1`, which is the
  default; meant for tests).
  """
  def start_link(opts \\ []) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Runs a sweep now and returns the deleted leases."
  @spec sweep(GenServer.server(), timeout()) :: {:ok, [Lease.t()]} | {:error, term()}
  def sweep(server \\ __MODULE__, timeout \\ 15_000), do: GenServer.call(server, :sweep, timeout)

  @impl true
  def init(opts) do
    configured =
      Application.get_env(:shatter, __MODULE__, [])
      |> Keyword.get(:interval_ms, @default_interval_ms)

    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, configured),
      delete_fun: Keyword.get(opts, :delete_fun, &Store.delete_expired/1)
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:sweep, _from, state), do: {:reply, do_sweep(state), state}

  @impl true
  def handle_info(:sweep, state) do
    do_sweep(state)
    schedule(state)
    {:noreply, state}
  end

  defp schedule(%{interval_ms: interval_ms}), do: Process.send_after(self(), :sweep, interval_ms)

  defp do_sweep(%{delete_fun: delete_fun}) do
    case delete_fun.(DateTime.utc_now()) do
      {:ok, deleted} = ok ->
        reclaimed(deleted)
        ok

      # The batches committed before the abort stay deleted: report them.
      {:error, reason, deleted} ->
        reclaimed(deleted)
        aborted(reason)

      {:error, reason} ->
        aborted(reason)
    end
  end

  defp reclaimed(deleted) do
    Enum.each(deleted, &Telemetry.lease_expired/1)
    if deleted != [], do: Logger.debug("LeaseReaper: reclaimed #{length(deleted)} lease(s)")
  end

  defp aborted(reason) do
    Logger.warning("LeaseReaper: sweep aborted, will retry next interval: #{inspect(reason)}")
    {:error, reason}
  end
end
