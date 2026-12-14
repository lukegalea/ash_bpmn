# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExpiredNoFlowTest do
  @moduledoc """
  A task that expires where none of its flows is for an expiry: the instance fails at the task
  and says why, rather than standing there as if somebody were at work on it.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Runtime.SweepWorker
  alias AshBpmn.Test.{Definition, HumanTask, Invoker, ProcessEvent, Resolver, Token}
  alias AshBpmn.TestRepo

  setup do
    Invoker.clear_calls()
    TestJobs.clear()
  end

  test "the instance fails at the task, and the event says why" do
    {instance, task} = expire!(~s(task.outcome = "rejected"))

    assert Ash.reload!(instance).status == :failed
    assert %{status: :completed, outcome: "expired"} = Ash.reload!(task)
    assert Ash.get!(Token, task.token_id).status == :dead

    assert [%{node_id: "Approve_1", token_id: token_id, data: data}] =
             events(instance, :action_failed)

    assert token_id == task.token_id
    assert data["reason"] == "no_flow_selected"
    assert data["error"] == "no outgoing flow selected from Approve_1 after the task expired"
    assert [_] = events(instance, :task_expired)
  end

  test "a condition that could not answer is named" do
    {instance, _task} = expire!("routing.nobody_set_this > 1")

    assert [%{data: %{"error" => error}}] = events(instance, :action_failed)
    assert error =~ "1 condition(s) evaluated to null: Flow_Expired"
  end

  test "the recovery sweep opens no second task" do
    {instance, _task} = expire!(~s(task.outcome = "rejected"))
    TestRepo.query!("UPDATE bpmn_tokens SET updated_at = now() - interval '3 hours'")

    assert {:ok, :swept} = SweepWorker.perform(%Oban.Job{args: %{}})

    assert [%{status: :completed}] = tasks(instance)
    assert [] = events(instance, :sweep_recovered)
  end

  test "a retry asks again, and goes on with the answer" do
    {instance, expired} = expire!(~s(task.outcome = "rejected"))

    assert {:ok, %{status: :running}} = AshBpmn.retry_instance(Ash.reload!(instance))
    assert [again] = Enum.reject(tasks(instance), &(&1.id == expired.id))
    assert again.status == :open

    approver = %{id: Resolver.role_member("approver")}
    assert {:ok, _task} = AshBpmn.complete_task(again, outcome: "approved", actor: approver)
    assert Ash.reload!(instance).status == :completed
    assert [{_, "grant", _}] = Invoker.recorded_calls()
  end

  # Starts a process whose approval has one flow for "approved" and one on `condition`, and lets
  # the approval expire.
  defp expire!(condition) do
    xml =
      "test/fixtures/expiry_routing.bpmn"
      |> File.read!()
      |> String.replace(~s(task.outcome = "expired"), String.replace(condition, ">", "&gt;"))

    key = "expired_no_flow_#{System.unique_integer([:positive])}"
    definition = %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        definition: definition,
        subject: %{id: Ash.UUID.generate(), __struct__: AshBpmn.Test.Subject}
      )

    [task] = tasks(instance)
    TestJobs.fire!("expire", task.id)
    {instance, task}
  end

  defp tasks(instance),
    do: HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()

  defp events(instance, kind) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == ^kind)
    |> Ash.read!()
  end
end
