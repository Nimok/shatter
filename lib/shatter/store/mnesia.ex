defmodule Shatter.Store.Mnesia do
  @moduledoc false
  # What every part of the store shares: the table names, the transaction
  # wrapper that detects quorum loss, and a guard for Mnesia calls that exit.

  require Logger

  @tables [:leases, :pools]

  @doc "The Shatter tables."
  @spec tables() :: [atom()]
  def tables, do: @tables

  @doc "See `Shatter.Store.transaction/1`."
  @spec transaction((-> result)) :: {:ok, result} | {:error, :no_majority} | {:error, term()}
        when result: term()
  def transaction(fun), do: fun |> :mnesia.transaction() |> transaction_result()

  @doc """
  Like `transaction/1`, but the transaction is never restarted: where Mnesia
  would restart it (a lock conflict it loses under wait-die, a node going down
  mid-commit), it returns `{:error, :nomore}` at once.
  """
  @spec transaction_once((-> result)) :: {:ok, result} | {:error, term()} when result: term()
  def transaction_once(fun), do: fun |> :mnesia.transaction(0) |> transaction_result()

  defp transaction_result(outcome) do
    case outcome do
      {:atomic, result} ->
        {:ok, result}

      {:aborted, {:no_majority, table}} ->
        Logger.warning(
          "Mnesia: quorum lost, no majority for table #{inspect(table)}; transaction aborted"
        )

        Shatter.Telemetry.quorum_lost()
        {:error, :no_majority}

      {:aborted, reason} ->
        {:error, reason}
    end
  end

  @doc "Runs `fun`; `fallback` if it exits (Mnesia stopped, a dirty read aborted)."
  @spec safe((-> result), fallback) :: result | fallback when result: term(), fallback: term()
  def safe(fun, fallback) do
    fun.()
  catch
    :exit, _ -> fallback
  end
end
