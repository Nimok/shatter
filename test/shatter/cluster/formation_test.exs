defmodule Shatter.Cluster.FormationTest do
  use ExUnit.Case, async: true

  alias Shatter.Cluster.Formation

  @a :"a@h"
  @b :"b@h"
  @c :"c@h"

  describe "a node whose schema has the tables" do
    test "loads them, whatever its peers are doing" do
      for peers <- [[], [{@a, :ready}], [{@a, :fresh}], [{@a, :loading}]], elapsed <- [true, false] do
        assert Formation.plan(@b, :has_tables, peers, elapsed) == :load_local
      end
    end
  end

  describe "a fresh node" do
    test "joins the peers that have the tables loaded, sorted" do
      peers = [{@c, :ready}, {@a, :fresh}, {:"d@h", :ready}]
      assert Formation.plan(@b, :fresh, peers, false) == {:join, [@c, :"d@h"]}
    end

    test "joins a ready peer even if its own name is the smallest" do
      assert Formation.plan(@a, :fresh, [{@b, :ready}], true) == {:join, [@b]}
    end

    test "joins rather than waits when one peer is ready and another still loading" do
      assert Formation.plan(@c, :fresh, [{@a, :loading}, {@b, :ready}], true) == {:join, [@b]}
    end

    test "waits while a peer is loading its tables, instead of creating a second set" do
      assert Formation.plan(@a, :fresh, [{@b, :loading}], true) == :wait
    end

    test "alone, waits for the formation window and then creates" do
      assert Formation.plan(@a, :fresh, [], false) == :wait
      assert Formation.plan(@a, :fresh, [], true) == :create
    end

    test "among fresh nodes only the smallest name creates, once the window has elapsed" do
      assert Formation.plan(@a, :fresh, [{@b, :fresh}, {@c, :fresh}], false) == :wait
      assert Formation.plan(@a, :fresh, [{@b, :fresh}, {@c, :fresh}], true) == :create
      assert Formation.plan(@b, :fresh, [{@a, :fresh}, {@c, :fresh}], true) == :wait
      assert Formation.plan(@c, :fresh, [{@a, :fresh}, {@b, :fresh}], true) == :wait
    end

    test "exactly one of several fresh nodes that see each other creates" do
      nodes = [@a, @b, @c]

      creators =
        for me <- nodes,
            Formation.plan(me, :fresh, for(n <- nodes, n != me, do: {n, :fresh}), true) == :create,
            do: me

      assert creators == [@a]
    end
  end
end
