# Runs inside the load-test server (e2e/load.sh: `mix run --no-halt e2e/load_sampler.exs`),
# after Shatter has started. Once a second it prints one line:
#
#   LOADSTAT t=12 offered=503 granted=498 failed=0 fail_reasons=%{} restarts=41 commits=1003
#     listener_q=0 handlers=7 leases=6012 mem_mb=88 run_q=0 ets_mb=20 proc_mb=40
#     log_writes=0 sweep_ms=0 swept=0 dump_ms=0 dcd_ms=0 mnesia_events=0 gc_ms=0
#
# Counters (offered, granted, failed, restarts, commits, log_writes, sweep_ms,
# swept, dump_ms, dcd_ms, mnesia_events) are per second, gc_ms is the longest
# in the second, the rest are gauges. load.sh greps these lines out of the
# container log. Once at the start it prints a LOADINFO line (node, the
# :leases storage type, Mnesia's dump settings), and a LOADEVENT line for each
# lease-reaper sweep, table dump to .DCD, log dump over 50 ms, long garbage
# collection or Mnesia system event, with the second it fell in.
#
#   offered/granted/failed   [:shatter, :lease, ...] telemetry events
#   restarts                 Mnesia transaction restarts (lock conflicts retried)
#   commits                  Mnesia transaction commits
#   listener_q               message queue of the single UDP listener process
#   handlers                 live RequestHandler processes
#   leases                   records in the leases table
#   run_q                    processes waiting for a scheduler
#   ets_mb/proc_mb           memory in ETS tables / process heaps
#   log_writes               Mnesia transaction-log writes (disc_copies only)
#   sweep_ms/swept           time spent in, and leases deleted by, the
#                            Shatter.LeaseReaper sweeps that ended this second
#   dump_ms/dcd_ms           time spent dumping Mnesia's transaction log, and
#                            within that rewriting whole tables to .DCD files
#   gc_ms                    longest garbage collection (> 50 ms) of any process
#   mnesia_events            Mnesia system events (dumps, overload, ...)
defmodule Shatter.LoadSampler do
  @counters [:offered, :granted, :failed]
  @event_counters [:sweep_ms, :swept, :dump_ms, :dcd_ms, :mnesia_events]

  def start do
    Logger.configure(level: String.to_existing_atom(System.get_env("LOG_LEVEL", "warning")))
    # The table must belong to a process that outlives this script's.
    spawn(&init/0)
  end

  defp init do
    table = :ets.new(:load_sampler, [:public, :set, write_concurrency: true])
    for c <- @counters, do: :ets.insert(table, {c, 0})
    :ets.insert(table, {:fail_reasons, %{}})
    for c <- @event_counters, do: :ets.insert(table, {c, 0})
    :ets.insert(table, {:gc_ms, 0})
    # Cumulative, never reset: a sweep's count is the difference across it.
    :ets.insert(table, {:expired_total, 0})
    :ets.insert(table, {:t, 0})
    spawn(fn -> watch(table) end)

    IO.puts(
      "LOADINFO node=#{node()} leases_storage=#{:mnesia.table_info(:leases, :storage_type)}" <>
        " dump_log_write_threshold=#{:mnesia.system_info(:dump_log_write_threshold)}" <>
        " dump_log_time_threshold=#{:mnesia.system_info(:dump_log_time_threshold)}" <>
        " dc_dump_limit=#{Application.get_env(:mnesia, :dc_dump_limit, 4)}"
    )

    :telemetry.attach_many(
      "load-sampler",
      [[:shatter, :lease, :offered], [:shatter, :lease, :granted], [:shatter, :lease, :allocation_failed]],
      &__MODULE__.handle_event/4,
      table
    )

    :telemetry.attach("load-sampler-expired", [:shatter, :lease, :expired], &__MODULE__.handle_event/4, table)

    loop(table, 0, totals())
  end

  # Collects the events behind sweep_ms/swept, dump_ms/dcd_ms, gc_ms and
  # mnesia_events, in a process of its own so the per-second loop's sleep does
  # not delay them. Durations come from call/return_from trace timestamps,
  # except a sweep's (below).
  @traced [
    # A dump of Mnesia's transaction log into the tables' files (disc_copies
    # only), and within it the rewrite of a whole table to its .DCD file.
    {{:mnesia_dumper, :opt_dump_log, 1}, :global, :dump},
    {{:mnesia_log, :ets2dcd, 1}, :global, :dcd}
  ]

  defp watch(table) do
    {:ok, _} = :mnesia.subscribe(:system)
    :erlang.system_monitor(self(), [{:long_gc, 50}])
    :erlang.trace(:all, true, [:call, :monotonic_timestamp])

    for {mfa, scope, _} <- @traced, do: :erlang.trace_pattern(mfa, [{:_, [], [{:return_trace}]}], [scope])

    # A sweep runs from the reaper's call to do_sweep/1 to its call to
    # schedule/1 right after (sweeps on the reaper's timer; nothing here calls
    # LeaseReaper.sweep/2). Neither is traced with its return value, which
    # would copy every deleted lease into this process; the leases a sweep
    # deleted are counted from its [:shatter, :lease, :expired] events.
    for f <- [:do_sweep, :schedule], do: :erlang.trace_pattern({Shatter.LeaseReaper, f, 1}, true, [:local])

    watch_loop(table, %{})
  end

  defp watch_loop(table, open) do
    receive do
      {:trace_ts, pid, :call, {Shatter.LeaseReaper, :do_sweep, _}, ts} ->
        watch_loop(table, Map.put(open, {pid, :sweep}, {ts, :ets.lookup_element(table, :expired_total, 2)}))

      {:trace_ts, pid, :call, {Shatter.LeaseReaper, :schedule, _}, ts} ->
        case Map.pop(open, {pid, :sweep}) do
          {nil, open} ->
            watch_loop(table, open)

          {{start, expired_before}, open} ->
            ms = :erlang.convert_time_unit(ts - start, :native, :millisecond)
            sweep(table, ms, :ets.lookup_element(table, :expired_total, 2) - expired_before)
            watch_loop(table, open)
        end

      {:trace_ts, pid, :call, {m, f, args}, ts} ->
        watch_loop(table, Map.put(open, {pid, {m, f, length(args)}}, {ts, args}))

      {:trace_ts, pid, :return_from, mfa, result, ts} ->
        {{start, args}, open} = Map.pop(open, {pid, mfa}, {nil, []})
        ms = if start, do: :erlang.convert_time_unit(ts - start, :native, :millisecond), else: 0
        {_, _, kind} = List.keyfind(@traced, mfa, 0)
        traced(table, kind, ms, args, result)
        watch_loop(table, open)

      {:monitor, pid, :long_gc, info} ->
        ms = info[:timeout]
        [{_, prev}] = :ets.lookup(table, :gc_ms)
        if ms > prev, do: :ets.insert(table, {:gc_ms, ms})

        event(table, "long_gc ms=#{ms} process=#{name(pid)} heap_words=#{info[:heap_size]} old_heap_words=#{info[:old_heap_size]}")
        watch_loop(table, open)

      {:mnesia_system_event, e} ->
        :ets.update_counter(table, :mnesia_events, 1)
        event(table, "mnesia #{inspect(e, limit: 8)}")
        watch_loop(table, open)

      _ ->
        watch_loop(table, open)
    end
  end

  defp sweep(table, ms, n) do
    :ets.update_counter(table, :sweep_ms, ms)
    :ets.update_counter(table, :swept, n)
    event(table, "sweep ms=#{ms} deleted=#{n} leases=#{leases()}")
  end

  # Log dumps run several times a second under load: count them, report only slow ones.
  defp traced(table, :dump, ms, _args, _result) do
    :ets.update_counter(table, :dump_ms, ms)
    if ms >= 50, do: event(table, "log_dump ms=#{ms}")
  end

  defp traced(table, :dcd, ms, [tab], _result) do
    :ets.update_counter(table, :dcd_ms, ms)
    event(table, "dcd_dump table=#{tab} ms=#{ms} size=#{:mnesia.table_info(tab, :size)}")
  end

  defp event(table, text) do
    [{_, t}] = :ets.lookup(table, :t)
    IO.puts("LOADEVENT t=#{t + 1} #{text}")
  end

  defp name(pid) do
    case Process.info(pid, [:registered_name, :initial_call, :dictionary]) do
      [registered_name: n, initial_call: _, dictionary: _] when n != [] ->
        inspect(n)

      [registered_name: _, initial_call: ic, dictionary: d] ->
        inspect(Keyword.get(d, :"$initial_call", ic))

      _ ->
        inspect(pid)
    end
  end

  def handle_event([:shatter, :lease, :offered], _, _, table), do: :ets.update_counter(table, :offered, 1)
  def handle_event([:shatter, :lease, :granted], _, _, table), do: :ets.update_counter(table, :granted, 1)
  def handle_event([:shatter, :lease, :expired], _, _, table), do: :ets.update_counter(table, :expired_total, 1)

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
    events = for c <- @event_counters, do: {c, swap(table, c)}
    [{_, gc_ms}] = :ets.lookup(table, :gc_ms)
    :ets.insert(table, {:gc_ms, 0})

    IO.puts(
      "LOADSTAT t=#{t + 1} " <>
        Enum.map_join(counts, " ", fn {k, v} -> "#{k}=#{v}" end) <>
        " fail_reasons=#{inspect(reasons)}" <>
        " restarts=#{now.restarts - prev.restarts} commits=#{now.commits - prev.commits}" <>
        " listener_q=#{listener_queue()} handlers=#{handlers()} leases=#{leases()}" <>
        " mem_mb=#{div(:erlang.memory(:total), 1_048_576)} run_q=#{:erlang.statistics(:total_run_queue_lengths)}" <>
        " ets_mb=#{div(:erlang.memory(:ets), 1_048_576)} proc_mb=#{div(:erlang.memory(:processes), 1_048_576)}" <>
        " log_writes=#{now.log_writes - prev.log_writes} " <>
        Enum.map_join(events, " ", fn {k, v} -> "#{k}=#{v}" end) <>
        " gc_ms=#{gc_ms}"
    )

    :ets.insert(table, {:t, t + 1})
    loop(table, t + 1, now)
  end

  # Read and reset a counter.
  defp swap(table, key) do
    [{_, v}] = :ets.lookup(table, key)
    :ets.update_counter(table, key, {2, -v})
    v
  end

  defp totals do
    %{
      restarts: :mnesia.system_info(:transaction_restarts),
      commits: :mnesia.system_info(:transaction_commits),
      log_writes: :mnesia.system_info(:transaction_log_writes)
    }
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
