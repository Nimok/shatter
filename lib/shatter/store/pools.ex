defmodule Shatter.Store.Pools do
  @moduledoc false
  # The :pools table: pool reads and writes, and finding the pool for a
  # client. Called through Shatter.Store, which documents the public functions.

  import Shatter.Store.Records, only: [pool_record: 1]

  alias Shatter.{IP, Pool}
  alias Shatter.Store.{Mnesia, Records}

  @spec insert(Pool.t()) :: :ok | {:error, term()}
  def insert(%Pool{} = pool) do
    case Mnesia.transaction(fn -> :mnesia.write(Records.from_pool(pool)) end) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec insert_new(Pool.t()) :: :ok | {:error, {:conflict, String.t()}} | {:error, term()}
  def insert_new(%Pool{} = pool) do
    Mnesia.transaction(fn ->
      existing = :mnesia.match_object(pool_record(_: :_)) |> Enum.map(&Records.to_pool/1)

      case conflict(existing, pool) do
        nil -> :mnesia.write(Records.from_pool(pool))
        message -> :mnesia.abort({:conflict, message})
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp conflict(existing, pool) do
    overlapping = Enum.find(existing, &ranges_overlap?(&1, pool))
    local = pool.local && Enum.find(existing, & &1.local)

    cond do
      overlapping -> "range overlaps pool #{overlapping.id}"
      local -> "a local pool already exists: #{local.id}"
      true -> nil
    end
  end

  defp ranges_overlap?(%Pool{} = a, %Pool{} = b) do
    IP.to_int(a.range_start) <= IP.to_int(b.range_end) and
      IP.to_int(b.range_start) <= IP.to_int(a.range_end)
  end

  @spec get(term()) :: {:ok, Pool.t()} | {:error, :not_found} | {:error, term()}
  def get(id) do
    case Mnesia.transaction(fn -> :mnesia.read(:pools, id) end) do
      {:ok, [record]} -> {:ok, Records.to_pool(record)}
      {:ok, []} -> {:error, :not_found}
      err -> err
    end
  end

  # After the delete commits, the pool's next-fit cursors are dropped on every
  # node (Shatter.Allocator.forget_pool/1).
  @spec delete(term()) :: :ok | {:error, term()}
  def delete(id) do
    case Mnesia.transaction(fn -> :mnesia.delete(:pools, id, :write) end) do
      {:ok, :ok} -> Shatter.Allocator.forget_pool(id)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec list() :: {:ok, [Pool.t()]} | {:error, term()}
  def list do
    case Mnesia.transaction(fn -> :mnesia.match_object(pool_record(_: :_)) end) do
      {:ok, records} -> {:ok, Enum.map(records, &Records.to_pool/1)}
      err -> err
    end
  end

  @spec find_for_giaddr(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  def find_for_giaddr({0, 0, 0, 0}) do
    case Mnesia.transaction(fn -> :mnesia.match_object(pool_record(local: true, _: :_)) end) do
      {:ok, records} -> records |> Enum.map(&Records.to_pool/1) |> lowest_id()
      err -> err
    end
  end

  def find_for_giaddr(giaddr),
    do: find(&(not &1.local and Pool.same_subnet?(&1, giaddr)))

  @spec find_for_ip(:inet.ip4_address()) :: {:ok, Pool.t()} | {:error, :no_pool | term()}
  def find_for_ip(ip), do: find(&Pool.contains?(&1, ip))

  defp find(match?) do
    with {:ok, pools} <- list(), do: pools |> Enum.filter(match?) |> lowest_id()
  end

  defp lowest_id([]), do: {:error, :no_pool}
  defp lowest_id(pools), do: {:ok, Enum.min_by(pools, & &1.id)}
end
