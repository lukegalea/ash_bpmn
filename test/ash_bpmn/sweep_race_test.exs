# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SweepRaceTest do
  @moduledoc """
  What happens to a step between the sweep reading it and the sweep holding its instance.

  On committed rows and separate connections. In each the sweep has found a step with no job
  and waits for the instance's lock; the case is what the holder of that lock, or a worker that
  needs no lock to claim, does meanwhile. The sweep asks again under the lock, so each finds one
  advance job at most.
  """

  use AshBpmn.CommittedCase, async: false

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshBpmn.Runtime.{AdvanceWorker, SweepWorker}
  alias AshBpmn.Test.{Definition, Instance, Invoker, ProcessEvent, Token}

  setup do
    previous = Application.get_env(:ash_bpmn, :oban_testing)
    Application.put_env(:ash_bpmn, :oban_testing, nil)
    start_supervised!({Oban, repo: TestRepo, testing: :manual})
    Invoker.set_result(:ok)
    on_exit(fn -> Application.put_env(:ash_bpmn, :oban_testing, previous) end)

    {instance, token} = stranded_step!()
    %{instance: instance, token: token}
  end

  test "the step is given a job: the sweep adds none", %{instance: instance, token: token} do
    assert [{:ok, :swept}] =
             in_turn(
               fn ->
                 lock_instance!(instance)
                 token |> args() |> AdvanceWorker.new() |> Oban.insert!()
               end,
               [&sweep/0]
             )

    assert [_the_one_given] = jobs()
    assert recoveries(instance) == []
  end

  test "the step is claimed, and runs: the sweep leaves it", %{instance: instance, token: token} do
    results =
      in_turn(fn -> lock_instance!(instance) end, [
        &sweep/0,
        fn ->
          AdvanceWorker.perform(%Oban.Job{attempt: 1, max_attempts: 10, args: args(token)})
        end
      ])

    assert results == [{:ok, :swept}, {:ok, :advanced}]
    assert recoveries(instance) == []
    assert Enum.map(jobs(), & &1.args["node_id"]) == ["End_1"]
  end

  test "the instance is cancelled: the sweep leaves it", %{instance: instance, token: token} do
    assert [{:ok, %{status: :cancelled}}, {:ok, :swept}] =
             in_turn(fn -> lock_instance!(instance) end, [
               fn -> AshBpmn.cancel_instance(instance) end,
               &sweep/0
             ])

    assert Ash.reload!(token).status == :dead
    assert {jobs(), recoveries(instance)} == {[], []}
  end

  test "another sweep hands it on: it is handed on once", %{instance: instance} do
    assert [{:ok, :swept}, {:ok, :swept}] =
             in_turn(fn -> lock_instance!(instance) end, [&sweep/0, &sweep/0])

    assert [_once] = recoveries(instance)
    assert [_once] = jobs()
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp sweep, do: SweepWorker.perform(%Oban.Job{args: %{}})

  defp stranded_step! do
    key = "race_#{System.unique_integer([:positive])}"
    xml = File.read!("test/fixtures/linear.bpmn")
    definition = %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()

    instance =
      Instance.create!(%{
        definition_id: definition.id,
        subject_type: to_string(AshBpmn.Test.Subject),
        subject_id: Ash.UUID.generate(),
        execution_context: :live
      })

    token = Token.create!(%{instance_id: instance.id, node_id: "Service_1", status: :active})

    TestRepo.query!(
      "UPDATE bpmn_tokens SET updated_at = now() - interval '1 hour' WHERE id = $1",
      [uuid(token)]
    )

    {instance, token}
  end

  defp args(token) do
    %{"instance_id" => token.instance_id, "token_id" => token.id, "node_id" => token.node_id}
  end

  defp lock_instance!(instance),
    do: TestRepo.query!("SELECT 1 FROM bpmn_instances WHERE id = $1 FOR UPDATE", [uuid(instance)])

  defp jobs, do: TestRepo.all(from(j in Oban.Job, order_by: j.id))

  defp recoveries(instance) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == :sweep_recovered)
    |> Ash.read!()
  end

  defp uuid(record), do: Ecto.UUID.dump!(record.id)
end
