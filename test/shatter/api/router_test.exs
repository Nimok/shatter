defmodule Shatter.API.RouterTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Shatter.API.Router
  alias Shatter.{Lease, Pool, Store}

  @opts Router.init([])

  @valid %{
    "range_start" => "10.0.0.100",
    "range_end" => "10.0.0.110",
    "subnet_mask" => "255.255.255.0",
    "gateway" => "10.0.0.1",
    "dns_servers" => ["1.1.1.1", "8.8.8.8"],
    "lease_duration_seconds" => 3600
  }

  # Same subnet as @valid, no overlap.
  @other_range Map.merge(@valid, %{"range_start" => "10.0.0.120", "range_end" => "10.0.0.130"})

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok
  end

  defp call(conn), do: Router.call(conn, @opts)

  defp post_json(path, body) do
    conn(:post, path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> call()
  end

  defp json_body(conn), do: Jason.decode!(conn.resp_body)

  defp assert_json(conn, status) do
    assert conn.status == status
    assert ["application/json" <> _] = get_resp_header(conn, "content-type")
    json_body(conn)
  end

  # Asserts the request was rejected as an invalid pool with exactly these field errors.
  defp assert_invalid(body, details) do
    conn = post_json("/pools", body)
    assert assert_json(conn, 422) == %{"error" => "invalid pool", "details" => details}
    assert {:ok, []} = Store.list_pools()
  end

  # ── POST /pools ────────────────────────────────────────────────────────────

  describe "POST /pools" do
    test "creates a pool and returns it with a generated string id" do
      conn = post_json("/pools", @valid)
      body = assert_json(conn, 201)

      assert %{"id" => id} = body
      assert is_binary(id) and id != ""

      assert body == Map.merge(@valid, %{"id" => id, "local" => false})

      assert {:ok, %Pool{} = pool} = Store.get_pool(id)
      assert pool.range_start == {10, 0, 0, 100}
      assert pool.range_end == {10, 0, 0, 110}
      assert pool.subnet_mask == {255, 255, 255, 0}
      assert pool.gateway == {10, 0, 0, 1}
      assert pool.dns_servers == [{1, 1, 1, 1}, {8, 8, 8, 8}]
      assert pool.lease_duration_seconds == 3600
      refute pool.local
    end

    test "honours local: true" do
      body = post_json("/pools", Map.put(@valid, "local", true)) |> assert_json(201)
      assert body["local"] == true
      assert {:ok, %Pool{local: true}} = Store.get_pool(body["id"])
    end

    test "generates distinct ids for each pool" do
      a = post_json("/pools", @valid) |> assert_json(201)
      b = post_json("/pools", @other_range) |> assert_json(201)
      refute a["id"] == b["id"]
    end

    test "accepts a single-address range" do
      body = Map.merge(@valid, %{"range_start" => "10.0.0.5", "range_end" => "10.0.0.5"})
      assert post_json("/pools", body).status == 201
    end

    test "accepts a content-type with a charset parameter" do
      conn =
        conn(:post, "/pools", Jason.encode!(@valid))
        |> put_req_header("content-type", "application/json; charset=utf-8")
        |> call()

      assert conn.status == 201
    end

    test "422 lists every missing required field" do
      details = Map.new(Map.keys(@valid), &{&1, "is required"})
      assert_invalid(%{}, details)
    end

    test "422 for a single missing field" do
      assert_invalid(Map.delete(@valid, "gateway"), %{"gateway" => "is required"})
    end

    test "422 for unknown fields" do
      assert_invalid(Map.put(@valid, "id", "mine"), %{"id" => "is not a known field"})
    end

    test "422 for IP fields that are not strings" do
      assert_invalid(Map.put(@valid, "range_start", 167_772_260), %{
        "range_start" => "must be a dotted-quad IPv4 address string"
      })
    end

    test "422 for malformed IPv4 addresses" do
      for bad <- ["10.0.0", "10.0.0.256", "not-an-ip", "::1", ""] do
        assert_invalid(Map.put(@valid, "gateway", bad), %{
          "gateway" => "must be a dotted-quad IPv4 address string"
        })
      end
    end

    test "422 when range_start is greater than range_end" do
      body = Map.merge(@valid, %{"range_start" => "10.0.0.110", "range_end" => "10.0.0.100"})
      assert_invalid(body, %{"range_start" => "must not be greater than range_end"})
    end

    test "422 for a non-contiguous subnet mask" do
      assert_invalid(Map.put(@valid, "subnet_mask", "255.0.255.0"), %{
        "subnet_mask" => "must be a contiguous, non-zero subnet mask"
      })
    end

    test "422 for an all-zero subnet mask" do
      assert_invalid(Map.put(@valid, "subnet_mask", "0.0.0.0"), %{
        "subnet_mask" => "must be a contiguous, non-zero subnet mask"
      })
    end

    test "422 when the range is outside the gateway's subnet" do
      body = Map.merge(@valid, %{"range_start" => "10.0.1.100", "range_end" => "10.0.1.110"})

      assert_invalid(body, %{
        "range_start" => "must be in the gateway's subnet",
        "range_end" => "must be in the gateway's subnet"
      })
    end

    test "422 when only range_end leaves the gateway's subnet" do
      body = Map.put(@valid, "range_end", "10.0.1.5")
      assert_invalid(body, %{"range_end" => "must be in the gateway's subnet"})
    end

    test "422 for non-positive or non-integer lease durations" do
      for bad <- [0, -60, 1.5, "3600", nil] do
        assert_invalid(Map.put(@valid, "lease_duration_seconds", bad), %{
          "lease_duration_seconds" => "must be a positive integer"
        })
      end
    end

    test "422 for an empty or non-list dns_servers" do
      for bad <- [[], "1.1.1.1", nil] do
        assert_invalid(Map.put(@valid, "dns_servers", bad), %{
          "dns_servers" => "must be a non-empty list of IPv4 address strings"
        })
      end
    end

    test "422 for an invalid entry in dns_servers" do
      assert_invalid(Map.put(@valid, "dns_servers", ["1.1.1.1", "nope"]), %{
        "dns_servers" => "must contain only IPv4 address strings"
      })
    end

    test "422 for a lease time that does not fit DHCP option 51 (32 bits)" do
      assert_invalid(Map.put(@valid, "lease_duration_seconds", 4_294_967_296), %{
        "lease_duration_seconds" => "must be at most 4294967295 (DHCP option 51 is 32 bits)"
      })

      assert post_json("/pools", Map.put(@valid, "lease_duration_seconds", 4_294_967_295)).status ==
               201
    end

    test "422 for more than 8 DNS servers" do
      nine = for i <- 1..9, do: "1.1.1.#{i}"

      assert_invalid(Map.put(@valid, "dns_servers", nine), %{
        "dns_servers" => "must list at most 8 servers"
      })
    end

    test "422 for a range that includes the subnet's network or broadcast address" do
      assert_invalid(
        Map.merge(@valid, %{
          "range_start" => "10.0.0.0",
          "range_end" => "10.0.0.20",
          "gateway" => "10.0.0.254"
        }),
        %{
          "range_start" => "range must not include the subnet's network address"
        }
      )

      assert_invalid(
        Map.merge(@valid, %{"range_start" => "10.0.0.200", "range_end" => "10.0.0.255"}),
        %{
          "range_end" => "range must not include the subnet's broadcast address"
        }
      )
    end

    test "422 for a range that includes the gateway" do
      assert_invalid(
        Map.merge(@valid, %{"range_start" => "10.0.0.1", "range_end" => "10.0.0.20"}),
        %{
          "gateway" => "must not be inside the range"
        }
      )
    end

    test "422 for a range larger than 65536 addresses" do
      body =
        Map.merge(@valid, %{
          "subnet_mask" => "255.254.0.0",
          "range_start" => "10.0.0.2",
          "range_end" => "10.1.0.2"
        })

      assert_invalid(body, %{"range_end" => "range must hold at most 65536 addresses"})
    end

    test "409 for a range that overlaps an existing pool" do
      %{"id" => first} = post_json("/pools", @valid) |> assert_json(201)

      overlapping =
        Map.merge(@valid, %{"range_start" => "10.0.0.105", "range_end" => "10.0.0.115"})

      conn = post_json("/pools", overlapping)

      assert assert_json(conn, 409) == %{
               "error" => "pool conflict",
               "details" => "range overlaps pool #{first}"
             }

      assert {:ok, [_]} = Store.list_pools()
    end

    test "409 for a second local pool" do
      %{"id" => first} = post_json("/pools", Map.put(@valid, "local", true)) |> assert_json(201)

      conn = post_json("/pools", Map.put(@other_range, "local", true))

      assert assert_json(conn, 409) == %{
               "error" => "pool conflict",
               "details" => "a local pool already exists: #{first}"
             }

      assert post_json("/pools", @other_range).status == 201
    end

    test "422 for a non-boolean local" do
      assert_invalid(Map.put(@valid, "local", "yes"), %{"local" => "must be a boolean"})
    end

    test "422 when the body is JSON but not an object" do
      conn = post_json("/pools", [@valid])
      assert assert_json(conn, 422) == %{"error" => "request body must be a JSON object"}
    end

    test "400 for a malformed JSON body" do
      conn =
        conn(:post, "/pools", ~s({"range_start": ))
        |> put_req_header("content-type", "application/json")
        |> call()

      assert assert_json(conn, 400) == %{"error" => "request body is not valid JSON"}
      assert {:ok, []} = Store.list_pools()
    end

    test "415 for a non-JSON content type" do
      conn =
        conn(:post, "/pools", "range_start=10.0.0.100")
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> call()

      assert assert_json(conn, 415) == %{"error" => "content-type must be application/json"}
    end

    test "415 when the content type is missing" do
      conn = conn(:post, "/pools", Jason.encode!(@valid)) |> call()
      assert assert_json(conn, 415) == %{"error" => "content-type must be application/json"}
      assert {:ok, []} = Store.list_pools()
    end

    test "413 for an oversized body" do
      conn =
        conn(
          :post,
          "/pools",
          Jason.encode!(Map.put(@valid, "padding", String.duplicate("x", 70_000)))
        )
        |> put_req_header("content-type", "application/json")
        |> call()

      assert assert_json(conn, 413) == %{"error" => "request body is too large"}
    end
  end

  # ── GET /pools ─────────────────────────────────────────────────────────────

  describe "GET /pools" do
    test "returns an empty array when there are no pools" do
      assert conn(:get, "/pools") |> call() |> assert_json(200) == []
    end

    test "returns every pool, including ones seeded with atom ids" do
      created = post_json("/pools", @valid) |> assert_json(201)

      :ok =
        Store.insert_pool(%Pool{
          id: :seeded,
          range_start: {192, 168, 1, 10},
          range_end: {192, 168, 1, 20},
          subnet_mask: {255, 255, 255, 0},
          gateway: {192, 168, 1, 1},
          dns_servers: [{9, 9, 9, 9}],
          lease_duration_seconds: 60,
          local: true
        })

      body = conn(:get, "/pools") |> call() |> assert_json(200)

      assert length(body) == 2
      assert created in body

      assert %{
               "id" => "seeded",
               "range_start" => "192.168.1.10",
               "range_end" => "192.168.1.20",
               "subnet_mask" => "255.255.255.0",
               "gateway" => "192.168.1.1",
               "dns_servers" => ["9.9.9.9"],
               "lease_duration_seconds" => 60,
               "local" => true
             } in body
    end
  end

  # ── DELETE /pools/:id ──────────────────────────────────────────────────────

  describe "DELETE /pools/:id" do
    test "204 and removes an existing pool" do
      %{"id" => id} = post_json("/pools", @valid) |> assert_json(201)

      conn = conn(:delete, "/pools/#{id}") |> call()
      assert conn.status == 204
      assert conn.resp_body == ""
      assert {:error, :not_found} = Store.get_pool(id)
    end

    test "deletes a pool seeded with an atom id by its string form" do
      :ok =
        Store.insert_pool(%Pool{
          id: :seeded,
          range_start: {10, 0, 0, 1},
          range_end: {10, 0, 0, 2},
          subnet_mask: {255, 255, 255, 0},
          gateway: {10, 0, 0, 1},
          dns_servers: [{1, 1, 1, 1}],
          lease_duration_seconds: 60
        })

      assert conn(:delete, "/pools/seeded") |> call() |> Map.fetch!(:status) == 204
      assert {:error, :not_found} = Store.get_pool(:seeded)
    end

    test "only deletes the addressed pool" do
      %{"id" => keep} = post_json("/pools", @valid) |> assert_json(201)
      %{"id" => drop} = post_json("/pools", @other_range) |> assert_json(201)

      assert conn(:delete, "/pools/#{drop}") |> call() |> Map.fetch!(:status) == 204
      assert {:ok, [%Pool{id: ^keep}]} = Store.list_pools()
    end

    test "404 for a pool that does not exist" do
      conn = conn(:delete, "/pools/does-not-exist") |> call()
      assert assert_json(conn, 404) == %{"error" => "pool not found"}
    end

    test "404 when deleting the same pool twice" do
      %{"id" => id} = post_json("/pools", @valid) |> assert_json(201)
      assert conn(:delete, "/pools/#{id}") |> call() |> Map.fetch!(:status) == 204

      assert conn(:delete, "/pools/#{id}") |> call() |> assert_json(404) == %{
               "error" => "pool not found"
             }
    end
  end

  # ── GET /leases ────────────────────────────────────────────────────────────

  describe "GET /leases" do
    defp lease(attrs) do
      struct!(
        %Lease{
          ip: {10, 0, 0, 100},
          mac: <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0x0F>>,
          expires_at:
            DateTime.add(DateTime.utc_now(), 3600, :second) |> DateTime.truncate(:second),
          state: :bound,
          granted_by_node: :"shatter@127.0.0.1"
        },
        attrs
      )
    end

    test "returns an empty array when there are no leases" do
      assert conn(:get, "/leases") |> call() |> assert_json(200) == []
    end

    test "renders every field of an active lease" do
      l = lease(hostname: "laptop", client_id: <<1, 0xAA, 0xBB>>)
      :ok = Store.insert_lease(l)

      assert conn(:get, "/leases") |> call() |> assert_json(200) == [
               %{
                 "ip" => "10.0.0.100",
                 "mac" => "aa:bb:cc:dd:ee:0f",
                 "expires_at" => DateTime.to_iso8601(l.expires_at),
                 "state" => "bound",
                 "hostname" => "laptop",
                 "client_id" => "01aabb",
                 "granted_by_node" => "shatter@127.0.0.1"
               }
             ]
    end

    test "renders absent optional fields as null" do
      :ok = Store.insert_lease(lease(state: :offered, granted_by_node: nil))

      assert [
               %{
                 "state" => "offered",
                 "hostname" => nil,
                 "client_id" => nil,
                 "granted_by_node" => nil
               }
             ] =
               conn(:get, "/leases") |> call() |> assert_json(200)
    end

    test "expires_at is ISO 8601 UTC" do
      :ok = Store.insert_lease(lease(expires_at: ~U[2099-01-02 03:04:05Z]))

      assert [%{"expires_at" => "2099-01-02T03:04:05Z"}] =
               conn(:get, "/leases") |> call() |> assert_json(200)
    end

    test "only returns active leases" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      :ok = Store.insert_lease(lease(ip: {10, 0, 0, 1}, state: :offered))
      :ok = Store.insert_lease(lease(ip: {10, 0, 0, 2}, state: :bound))
      :ok = Store.insert_lease(lease(ip: {10, 0, 0, 3}, state: :expired))
      :ok = Store.insert_lease(lease(ip: {10, 0, 0, 4}, state: :bound, expires_at: past))
      :ok = Store.insert_lease(lease(ip: {10, 0, 0, 5}, state: :offered, expires_at: past))

      ips = conn(:get, "/leases") |> call() |> assert_json(200) |> Enum.map(& &1["ip"])
      assert ips == ["10.0.0.1", "10.0.0.2"]
    end
  end

  # ── GET /status ────────────────────────────────────────────────────────────

  describe "GET /status" do
    defp status_lease(ip, attrs) do
      struct!(
        %Lease{
          ip: ip,
          mac: <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, elem(ip, 3)>>,
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
          state: :bound
        },
        attrs
      )
    end

    defp status_pool(id) do
      %Pool{
        id: id,
        range_start: {10, 0, 0, 100},
        range_end: {10, 0, 0, 110},
        subnet_mask: {255, 255, 255, 0},
        gateway: {10, 0, 0, 1},
        dns_servers: [{1, 1, 1, 1}],
        lease_duration_seconds: 3600,
        local: false
      }
    end

    defp status_with(status), do: Router.init(status: fn -> status end)

    test "returns the node's snapshot with the documented shape on a single node" do
      assert conn(:get, "/status") |> call() |> assert_json(200) == %{
               "node" => Atom.to_string(node()),
               "cluster_nodes" => [],
               "lease_count" => 0,
               "pool_count" => 0,
               "mnesia_status" => "running",
               "leases_by_node" => %{},
               "pools" => []
             }
    end

    test "cluster_nodes is empty on a single node" do
      assert Node.list() == []
      assert %{"cluster_nodes" => []} = conn(:get, "/status") |> call() |> assert_json(200)
    end

    test "lease_count counts only active leases" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      :ok = Store.insert_lease(status_lease({10, 0, 0, 1}, state: :offered))
      :ok = Store.insert_lease(status_lease({10, 0, 0, 2}, state: :bound))
      :ok = Store.insert_lease(status_lease({10, 0, 0, 3}, state: :expired))
      :ok = Store.insert_lease(status_lease({10, 0, 0, 4}, state: :bound, expires_at: past))
      :ok = Store.insert_lease(status_lease({10, 0, 0, 5}, state: :offered, expires_at: past))

      assert %{"lease_count" => 2} = conn(:get, "/status") |> call() |> assert_json(200)
    end

    test "pool_count counts every pool" do
      :ok = Store.insert_pool(status_pool("a"))
      :ok = Store.insert_pool(status_pool("b"))
      :ok = Store.insert_pool(status_pool(:seeded))

      assert %{"pool_count" => 3} = conn(:get, "/status") |> call() |> assert_json(200)
    end

    test "returns 200 with null counts when Mnesia is stopped" do
      opts =
        status_with(%{
          mnesia_status: :stopped,
          lease_count: nil,
          pool_count: nil,
          leases_by_node: nil,
          pools: nil
        })

      assert conn(:get, "/status") |> Router.call(opts) |> assert_json(200) == %{
               "node" => Atom.to_string(node()),
               "cluster_nodes" => [],
               "lease_count" => nil,
               "pool_count" => nil,
               "mnesia_status" => "stopped",
               "leases_by_node" => nil,
               "pools" => nil
             }
    end

    test "returns 200 and reports no_majority when the node has lost quorum" do
      opts =
        status_with(%{
          mnesia_status: :no_majority,
          lease_count: 4,
          pool_count: 1,
          leases_by_node: %{n1@host: 4},
          pools: [%{id: "a", size: 10, active: 4, declined: 0, utilization: 0.4}]
        })

      assert %{
               "mnesia_status" => "no_majority",
               "lease_count" => 4,
               "pool_count" => 1,
               "leases_by_node" => %{"n1@host" => 4},
               "pools" => [
                 %{
                   "id" => "a",
                   "size" => 10,
                   "active" => 4,
                   "declined" => 0,
                   "utilization" => 0.4
                 }
               ]
             } = conn(:get, "/status") |> Router.call(opts) |> assert_json(200)
    end

    test "leases_by_node and pools agree with lease_count, and pools are sorted by id" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      :ok =
        Store.insert_pool(%{
          status_pool("b")
          | range_start: {10, 0, 0, 1},
            range_end: {10, 0, 0, 4}
        })

      :ok =
        Store.insert_pool(%{
          status_pool(:a)
          | range_start: {10, 0, 1, 1},
            range_end: {10, 0, 1, 1}
        })

      :ok =
        Store.insert_pool(%{
          status_pool("c")
          | range_start: {10, 0, 2, 1},
            range_end: {10, 0, 2, 8}
        })

      :ok = Store.insert_lease(status_lease({10, 0, 0, 1}, granted_by_node: :n1@host))

      :ok =
        Store.insert_lease(
          status_lease({10, 0, 0, 2}, granted_by_node: :n2@host, state: :offered)
        )

      :ok =
        Store.insert_lease(
          status_lease({10, 0, 0, 3}, granted_by_node: :n1@host, state: :declined)
        )

      :ok =
        Store.insert_lease(
          status_lease({10, 0, 0, 4}, granted_by_node: :n2@host, expires_at: past)
        )

      :ok = Store.insert_lease(status_lease({10, 0, 1, 1}, granted_by_node: :n2@host))

      body = conn(:get, "/status") |> call() |> assert_json(200)

      assert body["lease_count"] == 3
      assert body["leases_by_node"] == %{"n1@host" => 1, "n2@host" => 2}
      assert body["leases_by_node"] |> Map.values() |> Enum.sum() == body["lease_count"]

      assert body["pools"] == [
               %{"id" => "a", "size" => 1, "active" => 1, "declined" => 0, "utilization" => 1.0},
               %{"id" => "b", "size" => 4, "active" => 2, "declined" => 1, "utilization" => 0.75},
               %{"id" => "c", "size" => 8, "active" => 0, "declined" => 0, "utilization" => 0.0}
             ]
    end

    test "a lease without granted_by_node is counted under \"unknown\"" do
      :ok = Store.insert_lease(status_lease({10, 0, 0, 1}, granted_by_node: nil))

      assert %{"lease_count" => 1, "leases_by_node" => %{"unknown" => 1}} =
               conn(:get, "/status") |> call() |> assert_json(200)
    end
  end

  # ── Fallback ───────────────────────────────────────────────────────────────

  test "unknown routes return 404 with a JSON body" do
    for {method, path} <- [{:get, "/"}, {:get, "/nope"}, {:put, "/pools/x"}, {:get, "/pools/x"}] do
      assert conn(method, path) |> call() |> assert_json(404) == %{"error" => "not found"}
    end
  end
end
