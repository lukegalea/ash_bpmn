# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.JoinRoutingTest do
  @moduledoc """
  What the token past a parallel join carries of what its branches carried: a value they agree
  on, a value only one of them changed, and nothing where they conflict.
  """

  use AshBpmn.DataCase, async: false

  import AshBpmn.Test.JoinDiagram

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{DecisionResolver, Invoker, ProcessEvent, Token}
  alias AshBpmn.TestRepo

  @ends [{:gateway, "Join"}, {:end, "Done"}]

  setup do
    TestJobs.clear()
    Invoker.clear_calls()
    previous = Application.get_env(:ash_bpmn, :decision_resolver)
    Application.put_env(:ash_bpmn, :decision_resolver, DecisionResolver)

    on_exit(fn ->
      DecisionResolver.reset()

      if previous,
        do: Application.put_env(:ash_bpmn, :decision_resolver, previous),
        else: Application.delete_env(:ash_bpmn, :decision_resolver)
    end)
  end

  describe "a value is kept" do
    test "that was promoted before the fork" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:service, "A"}, {:service, "B"} | @ends],
          [{"Start", "Rate"}, {"Rate", "Fork"} | branches(["A", "B"])]
        )

      assert carried(instance) == %{"tier" => "gold"}
      assert conflicts(instance) == nil
    end

    test "that one branch promoted, and the gateway after the join reads it" do
      instance =
        start!(
          [{:gateway, "Fork"}, {:set, "A", "gold"}, {:service, "B"}, {:gateway, "Join"}] ++
            [{:choice, "Which", "Plain"}, {:end, "Gold"}, {:end, "Plain"}],
          [{"Start", "Fork"}, {"Fork", "A"}, {"Fork", "B"}, {"A", "Join"}, {"B", "Join"}] ++
            [{"Join", "Which"}, {"Which", "Gold", ~s(routing.tier = "gold")}, {"Which", "Plain"}]
        )

      assert [_gold] = tokens_at(instance, "Gold")
      assert tokens_at(instance, "Plain") == []
      assert conflicts(instance) == nil
    end

    test "that two branches agree on" do
      instance =
        start!(
          [{:gateway, "Fork"}, {:set, "A", "gold"}, {:set, "B", "gold"} | @ends],
          [{"Start", "Fork"} | branches(["A", "B"])]
        )

      assert carried(instance) == %{"tier" => "gold"}
    end

    test "that only one branch changed since the fork" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:set, "A", "silver"}, {:service, "B"}] ++
            @ends,
          [{"Start", "Rate"}, {"Rate", "Fork"} | branches(["A", "B"])]
        )

      assert carried(instance) == %{"tier" => "silver"}
      assert conflicts(instance) == nil
    end

    test "of the branch that arrived, when the other was taken elsewhere" do
      instance =
        start!(
          [{:gateway, "Fork"}, {:set, "A", "gold"}, {:set, "B", "silver"}] ++
            [{:choice, "Leave", "Elsewhere"}, {:end, "Elsewhere"} | @ends],
          [{"Start", "Fork"}, {"Fork", "A"}, {"Fork", "B"}, {"A", "Join"}, {"B", "Leave"}] ++
            [{"Leave", "Elsewhere"}, {"Leave", "Join", "false"}, {"Join", "Done"}]
        )

      assert carried(instance) == %{"tier" => "gold"}
      assert conflicts(instance) == nil
    end
  end

  describe "a value is null" do
    test "where two branches promoted different ones, and the join says which" do
      instance =
        start!(
          [{:gateway, "Fork"}, {:set, "A", "gold"}, {:set, "B", "silver"} | @ends],
          [{"Start", "Fork"} | branches(["A", "B"])]
        )

      assert carried(instance) == %{}
      assert Ash.reload!(instance).status == :completed

      assert %{"tier" => values} = conflicts(instance)

      by_token = Map.new(tokens_at(instance, "Join"), &{&1.id, &1.routing["tier"]})
      assert Map.new(values, &{&1["token_id"], &1["value"]}) == by_token
      assert Enum.sort(Map.values(by_token)) == ["gold", "silver"]
    end

    test "where two branches changed the one from before the fork, also to the same" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:set, "A", "silver"}] ++
            [{:set, "B", "silver"}, {:service, "C"} | @ends],
          [{"Start", "Rate"}, {"Rate", "Fork"} | branches(["A", "B", "C"])]
        )

      assert carried(instance) == %{}
      assert %{"tier" => [_, _, _]} = conflicts(instance)
    end
  end

  describe "a fork inside a branch" do
    # B forks again, and both of its branches go to the one join.
    @nested [{"Start", "Rate"}, {"Rate", "Fork"}, {"Fork", "A"}, {"Fork", "B"}] ++
              [{"B", "Inner"}, {"Inner", "B1"}, {"Inner", "B2"}] ++
              [{"A", "Join"}, {"B1", "Join"}, {"B2", "Join"}, {"Join", "Done"}]

    test "counts as one branch: a change before it is one change" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:service, "A"}, {:set, "B", "silver"}] ++
            [{:gateway, "Inner"}, {:service, "B1"}, {:service, "B2"} | @ends],
          @nested
        )

      assert carried(instance) == %{"tier" => "silver"}
      assert conflicts(instance) == nil
    end

    test "has its own change settled against its own fork" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:service, "A"}, {:set, "B", "silver"}] ++
            [{:gateway, "Inner"}, {:set, "B1", "bronze"}, {:service, "B2"} | @ends],
          @nested
        )

      assert carried(instance) == %{"tier" => "bronze"}
    end

    test "in conflict leaves the name null, whatever the other branch has" do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:service, "A"}, {:service, "B"}] ++
            [{:gateway, "Inner"}, {:set, "B1", "bronze"}, {:set, "B2", "silver"} | @ends],
          @nested
        )

      assert carried(instance) == %{}
      assert %{"tier" => [_, _, _]} = conflicts(instance)
    end

    test "with a join of its own hands on what that join kept" do
      flows =
        [{"Start", "Fork"}, {"Fork", "A"}, {"Fork", "Inner"}, {"Inner", "B1"}, {"Inner", "B2"}] ++
          [{"B1", "InnerJoin"}, {"B2", "InnerJoin"}, {"InnerJoin", "Join"}] ++
          [{"A", "Join"}, {"Join", "Done"}]

      nodes = fn a ->
        [{:gateway, "Fork"}, a, {:gateway, "Inner"}, {:set, "B1", "bronze"}] ++
          [{:service, "B2"}, {:gateway, "InnerJoin"} | @ends]
      end

      assert {:service, "A"} |> nodes.() |> start!(flows) |> carried() == %{"tier" => "bronze"}

      differing = {:set, "A", "gold"} |> nodes.() |> start!(flows)
      assert carried(differing) == %{}
      assert %{"tier" => [_, _]} = conflicts(differing)
    end
  end

  test "each pass of a loop merges its own branches" do
    {:ok, passes} = Agent.start_link(fn -> 0 end)
    count = fn -> Agent.get_and_update(passes, &{"pass #{&1 + 1}", &1 + 1}) end

    instance =
      start!(
        [{:service, "Again"}, {:gateway, "Fork"}, {:set, "A", count}, {:service, "B"}] ++
          [{:gateway, "Join"}, {:choice, "Enough", "Done"}, {:end, "Done"}],
        [{"Start", "Again"}, {"Again", "Fork"}, {"Fork", "A"}, {"Fork", "B"}] ++
          [{"A", "Join"}, {"B", "Join"}, {"Join", "Enough"}] ++
          [{"Enough", "Again", ~s(routing.tier = "pass 1")}, {"Enough", "Done"}]
      )

    # The second fork carried "pass 1" on both branches, and one of them changed it.
    assert carried(instance) == %{"tier" => "pass 2"}
    assert [nil, nil] = all_conflicts(instance)
  end

  describe "a branch that waits at the join" do
    setup do
      instance =
        start!(
          [{:set, "Rate", "gold"}, {:gateway, "Fork"}, {:set, "A", "silver"}, {:task, "B"}] ++
            @ends,
          [{"Start", "Rate"}, {"Rate", "Fork"} | branches(["A", "B"])]
        )

      assert [%{status: :dead, routing: %{"tier" => "silver"}}] = tokens_at(instance, "Join")
      %{instance: instance}
    end

    test "has its value kept when the other arrives", %{instance: instance} do
      complete!(instance, "B")
      assert carried(instance) == %{"tier" => "silver"}
    end

    test "conflicts with the other when no token says where it came from", context do
      %{instance: instance} = context
      TestRepo.query!("UPDATE bpmn_tokens SET parent_token_id = NULL")

      complete!(instance, "B")
      assert carried(instance) == %{}
      assert %{"tier" => [_, _]} = conflicts(instance)
    end
  end

  test "the key of a multi-instance activity's element ends at the join" do
    instance =
      start!(
        [{:gateway, "Fork"}, {:task_for_each, "A", "item"}, {:set, "B", "gold"} | @ends],
        [{"Start", "Fork"} | branches(["A", "B"])],
        elements: ["one", "two"]
      )

    for _element <- 1..2, do: complete!(instance, "A")

    assert carried(instance) == %{"tier" => "gold"}
    assert conflicts(instance) == nil
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp branches(nodes),
    do: Enum.flat_map(nodes, &[{"Fork", &1}, {&1, "Join"}]) ++ [{"Join", "Done"}]

  defp carried(instance) do
    [token] = tokens_at(instance, "Done")
    token.routing
  end

  # What the join's one firing says of conflicts, or nil.
  defp conflicts(instance) do
    [conflicts] = all_conflicts(instance)
    conflicts
  end

  defp all_conflicts(instance) do
    ProcessEvent
    |> Ash.Query.filter(
      instance_id == ^instance.id and node_id == "Join" and kind == :node_completed
    )
    |> Ash.read!()
    |> Enum.map(& &1.data["routing_conflicts"])
  end

  defp tokens_at(instance, node_id) do
    Token |> Ash.Query.filter(instance_id == ^instance.id and node_id == ^node_id) |> Ash.read!()
  end
end
