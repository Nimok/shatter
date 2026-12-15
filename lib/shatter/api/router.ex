defmodule Shatter.API.Router do
  @moduledoc """
  HTTP management API: pool CRUD, lease visibility and node status. All
  responses are JSON.

  Pools are written to Mnesia through `Shatter.Store`, so a pool created on one
  node is visible to every node in the cluster.
  """

  # Options given to `init/1` are copied to `conn.assigns.router_opts`. The only
  # option is `:status`, a zero-arity function returning a `Shatter.Store.status()`
  # map (default `&Shatter.Store.status/0`); tests use it to simulate states such
  # as Mnesia being stopped.
  use Plug.Router, copy_opts_to_assign: :router_opts

  require Logger

  alias Plug.Conn
  alias Plug.Conn.Utils
  alias Shatter.API.{JSON, PoolParams}
  alias Shatter.{Lease, Store}

  # A pool definition is a few hundred bytes; anything far larger is not one.
  @max_body_bytes 64 * 1024

  plug(:match)
  plug(:dispatch)

  post "/pools" do
    with {:ok, params} <- read_json_object(conn),
         {:ok, pool} <- PoolParams.to_pool(params, generate_id()),
         :ok <- Store.insert_new_pool(pool) do
      json(conn, 201, JSON.pool(pool))
    else
      {:error, :unsupported_media_type} ->
        error(conn, 415, "content-type must be application/json")

      {:error, :malformed_json} ->
        error(conn, 400, "request body is not valid JSON")

      {:error, :too_large} ->
        error(conn, 413, "request body is too large")

      {:error, :not_an_object} ->
        error(conn, 422, "request body must be a JSON object")

      {:error, errors} when is_map(errors) ->
        json(conn, 422, %{error: "invalid pool", details: errors})

      {:error, {:conflict, message}} ->
        json(conn, 409, %{error: "pool conflict", details: message})

      {:error, reason} ->
        storage_error(conn, reason)
    end
  end

  get "/pools" do
    case Store.list_pools() do
      {:ok, pools} -> json(conn, 200, pools |> Enum.map(&JSON.pool/1) |> Enum.sort_by(& &1.id))
      {:error, reason} -> storage_error(conn, reason)
    end
  end

  # Ids are matched by their string form so pools seeded from code with atom ids
  # can be deleted over HTTP too. The lookup and the delete are separate
  # transactions; deleting an already-deleted pool is harmless.
  delete "/pools/:id" do
    with {:ok, pools} <- Store.list_pools(),
         %{id: real_id} <- Enum.find(pools, &(JSON.id(&1.id) == id)),
         :ok <- Store.delete_pool(real_id) do
      send_resp(conn, 204, "")
    else
      nil -> error(conn, 404, "pool not found")
      {:error, reason} -> storage_error(conn, reason)
    end
  end

  get "/leases" do
    now = DateTime.utc_now()

    case Store.list_leases() do
      {:ok, leases} ->
        body =
          leases
          |> Enum.filter(&Lease.active?(&1, now))
          |> Enum.sort_by(& &1.ip)
          |> Enum.map(&JSON.lease/1)

        json(conn, 200, body)

      {:error, reason} ->
        storage_error(conn, reason)
    end
  end

  # Never fails because of cluster or storage state: Store.status/0 does not
  # raise, and reports counts it cannot read as null.
  get "/status" do
    status_fun = Keyword.get(conn.assigns.router_opts, :status, &Store.status/0)
    status = status_fun.()

    json(conn, 200, %{
      node: Atom.to_string(node()),
      cluster_nodes: Enum.map(Node.list(), &Atom.to_string/1),
      lease_count: status.lease_count,
      pool_count: status.pool_count,
      mnesia_status: Atom.to_string(status.mnesia_status),
      leases_by_node: leases_by_node_json(status.leases_by_node),
      pools: pools_json(status.pools)
    })
  end

  match _ do
    error(conn, 404, "not found")
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp read_json_object(conn) do
    with :ok <- require_json_content_type(conn) do
      case Conn.read_body(conn, length: @max_body_bytes) do
        {:ok, body, _conn} -> decode_object(body)
        {:more, _partial, _conn} -> {:error, :too_large}
        {:error, _reason} -> {:error, :malformed_json}
      end
    end
  end

  defp decode_object(body) do
    case Jason.decode(body) do
      {:ok, %{} = params} -> {:ok, params}
      {:ok, _other} -> {:error, :not_an_object}
      {:error, _} -> {:error, :malformed_json}
    end
  end

  defp require_json_content_type(conn) do
    case Conn.get_req_header(conn, "content-type") do
      [content_type | _] ->
        case Utils.media_type(content_type) do
          {:ok, "application", "json", _params} -> :ok
          _ -> {:error, :unsupported_media_type}
        end

      [] ->
        {:error, :unsupported_media_type}
    end
  end

  defp generate_id, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  defp storage_error(conn, :no_majority) do
    error(
      conn,
      503,
      "no majority: this node cannot reach a majority of the cluster, so it accepts no writes"
    )
  end

  defp storage_error(conn, reason) do
    Logger.warning("API storage error: #{inspect(reason)}")
    error(conn, 503, "storage unavailable")
  end

  defp leases_by_node_json(nil), do: nil

  defp leases_by_node_json(by_node),
    do: Map.new(by_node, fn {node, count} -> {node_name(node), count} end)

  # A lease written without `granted_by_node` (none of Shatter's own writes).
  defp node_name(nil), do: "unknown"
  defp node_name(node), do: Atom.to_string(node)

  defp pools_json(nil), do: nil

  defp pools_json(pools),
    do: pools |> Enum.map(&%{&1 | id: JSON.id(&1.id)}) |> Enum.sort_by(& &1.id)

  defp error(conn, status, message), do: json(conn, status, %{error: message})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
