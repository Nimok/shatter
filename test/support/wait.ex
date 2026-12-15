defmodule Shatter.Test.Wait do
  @moduledoc """
  Waits for tests that end as soon as what they wait for has happened, instead
  of sleeping for a guessed time.
  """

  @doc """
  Polls `fun` every `interval` ms until it returns a truthy value, and returns
  that value. Raises an assertion error if `timeout` ms pass first.
  """
  def eventually(fun, timeout \\ 1_000, interval \\ 10) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline, interval)
  end

  defp do_eventually(fun, deadline, interval) do
    case fun.() do
      falsy when falsy in [nil, false] ->
        if System.monotonic_time(:millisecond) > deadline do
          raise ExUnit.AssertionError,
            message: "condition not met in time; last value: #{inspect(falsy)}"
        else
          Process.sleep(interval)
          do_eventually(fun, deadline, interval)
        end

      value ->
        value
    end
  end

  @doc "Waits until `pid` has exited and returns its exit reason."
  def await_exit(pid, timeout \\ 1_000) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> reason
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        raise ExUnit.AssertionError, message: "#{inspect(pid)} still alive after #{timeout} ms"
    end
  end

  @doc """
  Runs `fun`, which makes the listener start `count` request handlers under the
  handler supervisor `sup`, and waits until each of them has exited. Returns
  what `fun` returns.

  For messages that get no reply (RELEASE, DECLINE), where nothing else shows
  that the handler has run: the supervisor is traced for the duration, so each
  handler is caught as it is spawned, however soon it exits.
  """
  def await_handlers(sup, fun, count \\ 1, timeout \\ 1_000) do
    sup_pid = GenServer.whereis(sup)
    1 = :erlang.trace(sup_pid, true, [:procs])

    try do
      result = fun.()

      for _ <- 1..count do
        receive do
          {:trace, ^sup_pid, :spawn, pid, _mfa} -> pid
        after
          timeout ->
            raise ExUnit.AssertionError,
              message: "no request handler started under #{inspect(sup)} within #{timeout} ms"
        end
      end
      |> Enum.each(&await_exit(&1, timeout))

      result
    after
      :erlang.trace(sup_pid, false, [:procs])
      flush_trace(sup_pid)
    end
  end

  defp flush_trace(pid) do
    receive do
      trace when elem(trace, 0) == :trace and elem(trace, 1) == pid -> flush_trace(pid)
    after
      0 -> :ok
    end
  end
end
