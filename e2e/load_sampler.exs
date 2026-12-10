# Runs inside the load-test server (e2e/load.sh: `mix run --no-halt e2e/load_sampler.exs`),
# after Shatter has started. Once a second it prints one line:
#
#   LOADSTAT t=12 offered=503 granted=498 failed=0 fail_reasons=%{} restarts=41 commits=1003
#     listener_q=0 handlers=7 leases=6012 mem_mb=88 run_q=0
#
# Counters (offered, granted, failed, restarts, commits) are per second, the
# rest are gauges. load.sh greps these lines out of the container log.
#
#   offered/granted/failed   [:shatter, :lease, ...] telemetry events
#   restarts                 Mnesia transaction restarts (lock conflicts retried)
#   commits                  Mnesia transaction commits
#   listener_q               message queue of the single UDP listener process
#   handlers                 live RequestHandler processes
#   leases                   records in the leases table
#   run_q                    processes waiting for a scheduler
defmodule Shatter.LoadSampler do
  @counters [:offered, :granted, :failed]

  def start do
    Logger.configure(level: String.to_existing_atom(System.get_env("LOG_LEVEL", "warning")))
    # The table must belong to a process that outlives this script's.
    spawn(&init/0)
  end

  defp init do
    table = :ets.new(:load_sampler, [:public, :set, write_concurrency: true])
    for c <- @counters, do: :ets.insert(table, {c, 0})
    :ets.insert(table, {:fail_reasons, %{}})

    :telemetry.attach_many(
      "load-sampler",
      [[:shatter, :lease, :offered], [:shatter, :lease, :granted], [:shatter, :lease, :allocation_failed]],
      &__MODULE__.handle_event/4,
      table
    )

    loop(table, 0, totals())
  end

  def handle_event([:shatter, :lease, :offered], _, _, table), do: :ets.update_counter(table, :offered, 1)
  def handle_event([:shatter, :lease, :granted], _, _, table), do: :ets.update_counter(table, :granted, 1)

  def handle_event([:shatter, :lease, :allocation_failed], _, %{reason: reason}, table) do
    :ets.update_counter(table, :failed, 1)
    # Rare enough that a non-atomic map update is fine for a diagnostic.
    [{_, reasons}] = :ets.lookup(table, :fail_reasons)
    :ets.insert(table, {:fail_reasons, Map.update(reasons, reason_key(reason), 1, &(&1 + 1))})
  end

  defp reason_key(reason) when is_atom(reason), do: reason
  defp reason_key(reason) when is_tuple(reason), do: elem(reason, 0)
  defp reason_key(_), do: :other

  defp loop(table, t, prev) do
    Process.sleep(1000)
    now = totals()
    counts = for c <- @counters, do: {c, swap(table, c)}
    [{_, reasons}] = :ets.lookup(table, :fail_reasons)
    :ets.insert(table, {:fail_reasons, %{}})

    IO.puts(
      "LOADSTAT t=#{t + 1} " <>
        Enum.map_join(counts, " ", fn {k, v} -> "#{k}=#{v}" end) <>
        " fail_reasons=#{inspect(reasons)}" <>
        " restarts=#{now.restarts - prev.restarts} commits=#{now.commits - prev.commits}" <>
        " listener_q=#{listener_queue()} handlers=#{handlers()} leases=#{leases()}" <>
        " mem_mb=#{div(:erlang.memory(:total), 1_048_576)} run_q=#{:erlang.statistics(:total_run_queue_lengths)}"
    )

    loop(table, t + 1, now)
  end

  # Read and reset a counter.
  defp swap(table, key) do
    [{_, v}] = :ets.lookup(table, key)
    :ets.update_counter(table, key, {2, -v})
    v
  end

  defp totals do
    %{restarts: :mnesia.system_info(:transaction_restarts), commits: :mnesia.system_info(:transaction_commits)}
  end

  defp listener_queue do
    case Enum.find(Supervisor.which_children(Shatter.NetworkSupervisor), &match?({Shatter.Network.Listener, _, _, _}, &1)) do
      {_, pid, _, _} when is_pid(pid) -> pid |> Process.info(:message_queue_len) |> elem(1)
      _ -> -1
    end
  end

  defp handlers, do: DynamicSupervisor.count_children(Shatter.Network.HandlerSupervisor).active

  defp leases, do: :mnesia.table_info(:leases, :size)
end

Shatter.LoadSampler.start()
