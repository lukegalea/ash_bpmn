# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.JoinRoutingRaceTest do
  @moduledoc """
  Two branches that arrive at a join at the same moment, each on a connection of its own: the
  join fires once and carries on what both brought.
  """

  use AshBpmn.CommittedCase, async: false

  import AshBpmn.Test.JoinDiagram

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{DecisionResolver, Token}

  setup do
    TestJobs.clear()
    previous = Application.get_env(:ash_bpmn, :decision_resolver)
    Application.put_env(:ash_bpmn, :decision_resolver, DecisionResolver)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_bpmn, :decision_resolver, previous),
        else: Application.delete_env(:ash_bpmn, :decision_resolver)
    end)
  end

  for {order, first, second} <- [{"the one that set it last", "A", "B"}, {"first", "B", "A"}] do
    test "the value one of them set is kept, #{order}" do
      instance =
        start!(
          [{:gateway, "Fork"}, {:task, "A"}, {:set, "Rate", "gold"}, {:task, "B"}] ++
            [{:gateway, "Join"}, {:end, "Done"}],
          [{"Start", "Fork"}, {"Fork", "A"}, {"Fork", "Rate"}, {"Rate", "B"}] ++
            [{"A", "Join"}, {"B", "Join"}, {"Join", "Done"}]
        )

      results =
        in_turn(fn -> hold!(instance) end, [
          fn -> complete!(instance, unquote(first)) end,
          fn -> complete!(instance, unquote(second)) end
        ])

      assert [{:ok, _}, {:ok, _}] = results

      assert [%{routing: %{"tier" => "gold"}}] =
               Token
               |> Ash.Query.filter(instance_id == ^instance.id and node_id == "Done")
               |> Ash.read!()
    end
  end

  defp hold!(instance) do
    TestRepo.query!("SELECT 1 FROM bpmn_instances WHERE id = $1 FOR UPDATE", [
      Ecto.UUID.dump!(instance.id)
    ])
  end
end
