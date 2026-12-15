defmodule Shatter.LeaseTest do
  use ExUnit.Case, async: true

  alias Shatter.Lease

  defp offered_lease do
    %Lease{
      ip: {192, 168, 1, 10},
      mac: "aa:bb:cc:dd:ee:ff",
      expires_at: ~U[2026-05-01 00:00:00Z],
      state: :offered,
      hostname: nil,
      client_id: nil,
      requested_options: [],
      granted_by_node: :node1
    }
  end

  describe "active?/2" do
    @before_expiry ~U[2026-04-30 23:59:59Z]

    test "offered and bound leases are active before expires_at" do
      assert Lease.active?(offered_lease(), @before_expiry)
      assert Lease.active?(%{offered_lease() | state: :bound}, @before_expiry)
    end

    test "a lease is inactive at and after expires_at, whatever its state" do
      lease = %{offered_lease() | state: :bound}
      refute Lease.active?(lease, lease.expires_at)
      refute Lease.active?(lease, ~U[2026-05-02 00:00:00Z])
    end

    test "an :expired lease is inactive even before expires_at" do
      refute Lease.active?(%{offered_lease() | state: :expired}, @before_expiry)
    end
  end
end
