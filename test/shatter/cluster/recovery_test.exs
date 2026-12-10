defmodule Shatter.Cluster.RecoveryTest do
  use ExUnit.Case, async: true

  alias Shatter.Cluster.Recovery

  defp info(node, status, lost_majority_at \\ nil),
    do: %{node: node, status: status, lost_majority_at: lost_majority_at}

  test "the minority side reloads from the majority side" do
    assert Recovery.decide(info(:"n3@h", :no_majority, 100), info(:"n1@h", :running)) == {:reload_from, :"n1@h"}
  end

  test "the majority side keeps its data" do
    assert Recovery.decide(info(:"n1@h", :running), info(:"n3@h", :no_majority, 100)) == :keep
  end

  test "two nodes that both have a majority keep their data" do
    assert Recovery.decide(info(:"n1@h", :running), info(:"n2@h", :running)) == :keep
  end

  test "nothing is reloaded from, or by, a node whose Mnesia is stopped" do
    assert Recovery.decide(info(:"n3@h", :no_majority, 100), info(:"n1@h", :stopped)) == :keep
    assert Recovery.decide(info(:"n3@h", :stopped), info(:"n1@h", :running)) == :keep
  end

  describe "when neither side has a majority" do
    test "the node that lost its majority earlier reloads from the one that lost it later" do
      earlier = info(:"n3@h", :no_majority, 1_000)
      later = info(:"n1@h", :no_majority, 2_000)

      assert Recovery.decide(earlier, later) == {:reload_from, :"n1@h"}
      assert Recovery.decide(later, earlier) == :keep
    end

    test "a node that never lost a majority while running counts as the oldest" do
      never = info(:"n1@h", :no_majority, nil)
      lost = info(:"n3@h", :no_majority, 1_000)

      assert Recovery.decide(never, lost) == {:reload_from, :"n3@h"}
      assert Recovery.decide(lost, never) == :keep
    end

    test "on a tie the smaller node name keeps its data" do
      for t <- [nil, 1_000] do
        a = info(:"a@h", :no_majority, t)
        b = info(:"b@h", :no_majority, t)

        assert Recovery.decide(a, b) == :keep
        assert Recovery.decide(b, a) == {:reload_from, :"a@h"}
      end
    end
  end
end
