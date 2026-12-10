defmodule Shatter.StoreTest do
  use ExUnit.Case, async: false

  alias Shatter.{Lease, Store}

  setup do
    {:atomic, :ok} = :mnesia.clear_table(:leases)
    {:atomic, :ok} = :mnesia.clear_table(:pools)
    :ok
  end

  @lease %Lease{
    ip: {192, 168, 1, 100},
    mac: <<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>,
    expires_at: ~U[2026-05-01 00:00:00Z],
    state: :offered
  }

  test "insert_lease and get_lease_by_ip round-trip" do
    assert :ok = Store.insert_lease(@lease)
    assert {:ok, @lease} == Store.get_lease_by_ip({192, 168, 1, 100})
  end

  test "get_lease_by_mac returns lease for known MAC" do
    assert :ok = Store.insert_lease(@lease)
    assert {:ok, @lease} == Store.get_lease_by_mac(<<0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF>>)
  end

  test "get_lease_by_mac returns not_found for unknown MAC" do
    assert {:error, :not_found} = Store.get_lease_by_mac(<<0x00, 0x11, 0x22, 0x33, 0x44, 0x55>>)
  end

  test "update_lease overwrites existing lease" do
    assert :ok = Store.insert_lease(@lease)
    updated = %{@lease | state: :bound}
    assert :ok = Store.update_lease(updated)
    assert {:ok, ^updated} = Store.get_lease_by_ip(@lease.ip)
  end

  test "delete_lease removes the lease" do
    assert :ok = Store.insert_lease(@lease)
    assert :ok = Store.delete_lease(@lease.ip)
    assert {:error, :not_found} = Store.get_lease_by_ip(@lease.ip)
  end

  test "list_leases returns all inserted leases" do
    lease2 = %Lease{
      ip: {192, 168, 1, 101},
      mac: <<0x11, 0x22, 0x33, 0x44, 0x55, 0x66>>,
      expires_at: ~U[2026-05-01 00:00:00Z],
      state: :offered
    }

    assert :ok = Store.insert_lease(@lease)
    assert :ok = Store.insert_lease(lease2)
    {:ok, leases} = Store.list_leases()
    assert length(leases) == 2
    assert @lease in leases
    assert lease2 in leases
  end

  describe "match-spec guards on expires_at" do
    # Runs the guards in a match spec over `datetime`, as ETS does.
    defp ms_after?(datetime, now), do: ms_run(datetime, :>, now)
    defp ms_before?(datetime, now), do: ms_run(datetime, :<, now)

    defp ms_run(datetime, op, now) do
      spec =
        :ets.match_spec_compile([
          {:"$1", [Store.ms_comparable_datetime(:"$1"), Store.ms_expires(op, :"$1", now)], [true]}
        ])

      :ets.match_spec_run([datetime], spec) == [true]
    end

    test "agree with DateTime.compare/2 on UTC date-times" do
      now = ~U[2026-12-31 23:59:59.500000Z]

      for delta_us <- [
            -400_000_000_000,
            -86_400_000_000,
            -1_000_000,
            -1,
            0,
            1,
            499_999,
            500_001,
            31_536_000_000_000
          ],
          datetime = DateTime.add(now, delta_us, :microsecond),
          # Same instant at a lower precision: the precision must not matter.
          datetime <- [datetime, %{datetime | microsecond: {elem(datetime.microsecond, 0), 3}}] do
        assert ms_after?(datetime, now) == (DateTime.compare(datetime, now) == :gt),
               "#{inspect(datetime)} after #{now}"

        assert ms_before?(datetime, now) == (DateTime.compare(datetime, now) == :lt),
               "#{inspect(datetime)} before #{now}"
      end
    end

    test "compare against `now` given in another offset by its instant" do
      utc = ~U[2026-06-01 12:00:00Z]

      now = %{
        DateTime.add(utc, 3600, :second)
        | time_zone: "Etc/Test",
          zone_abbr: "TST",
          utc_offset: 3600
      }

      assert ms_after?(DateTime.add(utc, 1, :second), now)
      assert ms_before?(DateTime.add(utc, -1, :second), now)
    end

    test "reject what they cannot compare, so callers fall back to DateTime.compare/2" do
      spec = :ets.match_spec_compile([{:"$1", [Store.ms_comparable_datetime(:"$1")], [true]}])

      offset = %{
        ~U[2026-06-01 12:00:00Z]
        | time_zone: "Etc/Test",
          zone_abbr: "TST",
          utc_offset: 3600
      }

      assert :ets.match_spec_run([~U[2026-06-01 12:00:00Z]], spec) == [true]
      assert :ets.match_spec_run([offset, ~N[2026-06-01 12:00:00], nil, :never], spec) == []
    end
  end

  describe "delete_expired/1" do
    test "deletes leases past expires_at or :expired, and keeps the others" do
      now = DateTime.utc_now()

      at = fn n, state, expires_at ->
        %{@lease | ip: {192, 168, 1, n}, state: state, expires_at: expires_at}
      end

      lapsed = at.(1, :bound, DateTime.add(now, -1, :second))
      released = at.(2, :expired, DateTime.add(now, 3600, :second))
      active = at.(3, :bound, DateTime.add(now, 3600, :second))
      # Instants an hour in the past and future, at offsets whose wall clocks say the opposite.
      lapsed_offset = at.(4, :bound, in_offset(DateTime.add(now, -3600, :second), 2 * 3600))
      active_offset = at.(5, :offered, in_offset(DateTime.add(now, 3600, :second), -5 * 3600))

      for lease <- [lapsed, released, active, lapsed_offset, active_offset],
          do: :ok = Store.insert_lease(lease)

      assert {:ok, deleted} = Store.delete_expired(now)
      assert Enum.sort_by(deleted, & &1.ip) == [lapsed, released, lapsed_offset]
      assert {:ok, left} = Store.list_leases()
      assert Enum.sort_by(left, & &1.ip) == [active, active_offset]
    end

    test "deletes more leases than fit one batch" do
      now = DateTime.utc_now()

      expired =
        for i <- 1..1_200,
            do: %{
              @lease
              | ip: {10, 0, div(i, 256), rem(i, 256)},
                expires_at: DateTime.add(now, -1, :second)
            }

      Enum.each(expired, &(:ok = Store.insert_lease(&1)))

      assert {:ok, deleted} = Store.delete_expired(now)
      assert length(deleted) == 1_200
      assert {:ok, []} = Store.list_leases()
    end

    test "takes no table lock: a transaction holding another lease's lock does not hold it up" do
      now = DateTime.utc_now()

      lapsed = %{
        @lease
        | ip: {192, 168, 1, 1},
          state: :bound,
          expires_at: DateTime.add(now, -1, :second)
      }

      active = %{
        @lease
        | ip: {192, 168, 1, 2},
          state: :bound,
          expires_at: DateTime.add(now, 3600, :second)
      }

      :ok = Store.insert_lease(lapsed)
      :ok = Store.insert_lease(active)

      parent = self()

      holder =
        spawn(fn ->
          :mnesia.transaction(fn ->
            :mnesia.read(:leases, active.ip, :write)
            send(parent, :locked)
            receive do: (:release -> :ok)
          end)
        end)

      assert_receive :locked
      task = Task.async(fn -> Store.delete_expired(now) end)
      assert {:ok, [^lapsed]} = Task.await(task, 1_000)
      send(holder, :release)
    end
  end

  defp in_offset(%DateTime{} = utc, offset) do
    %{
      DateTime.add(utc, offset, :second)
      | time_zone: "Etc/Test",
        zone_abbr: "TST",
        utc_offset: offset
    }
  end
end
