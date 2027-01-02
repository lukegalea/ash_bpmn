# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ReleaseTaskTest do
  @moduledoc """
  `AshBpmn.release_task/2`: a claimed task is given back without its holder.
  """

  # async: false: it clears the stored timer jobs (`AshBpmn.Runtime.Oban.TestJobs`), one ETS
  # table for the whole VM.
  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs

  alias AshBpmn.Test.{
    Definition,
    FaultInjection,
    HumanTask,
    Instance,
    ProcessEvent,
    StandingResolver,
    Subject,
    TaskCandidate
  }

  setup do
    TestJobs.clear()
    FaultInjection.clear()
    :ok
  end

  test "a holder who no longer qualifies is stuck until somebody else releases the task" do
    ScopedEnv.Test.put_env(:ash_bpmn, :assignment_resolver, StandingResolver)
    {task, [holder, other]} = task!()
    {:ok, _} = AshBpmn.claim_task(task, actor: holder)

    StandingResolver.stage(:answer, fn %{principal: %{id: id}} ->
      if id == holder.id, do: {:error, "the role has ended"}, else: :ok
    end)

    assert {:error, _} = AshBpmn.complete_task(task, outcome: :approved, actor: holder)
    assert {:error, _} = AshBpmn.complete_task(task, outcome: :approved, actor: other)

    manager = %{id: Ash.UUID.generate()}
    assert {:ok, released} = AshBpmn.release_task(task, reason: "role ended", actor: manager)
    assert %{status: :open, assignee_type: nil, assignee_id: nil, claimed_at: nil} = released

    assert [event] = events(task, :task_released)

    assert event.data == %{
             "reason" => "role ended",
             "released_by_id" => manager.id,
             "from_type" => "user",
             "from_id" => holder.id
           }

    assert {:error, _} = AshBpmn.claim_task(task, actor: holder)
    assert {:ok, _} = AshBpmn.complete_task(task, outcome: :approved, actor: other)
  end

  test "who delegated the task before is not carried to whoever claims it next" do
    {task, [holder, other]} = task!()
    {:ok, _} = AshBpmn.claim_task(task, actor: holder)

    {:ok, delegated} =
      AshBpmn.delegate_task(task, to_principal: %{type: :user, id: other.id}, actor: holder)

    assert delegated.delegated_from_id == holder.id
    assert {:ok, %{delegated_from_id: nil}} = AshBpmn.release_task(task, reason: "away")
  end

  test "a process's task is released, and its process carries on from the next claim" do
    task = process_task!()
    manager = candidate_actor(task)
    {:ok, _} = AshBpmn.claim_task(task, actor: manager)

    assert {:ok, %{status: :open}} = AshBpmn.release_task(task, reason: "away")
    assert [%{instance_id: instance_id}] = events(task, :task_released)
    assert instance_id == task.instance_id

    assert {:ok, _} = AshBpmn.complete_task(task, outcome: :rejected, actor: manager)
    assert Ash.get!(Instance, task.instance_id).status == :completed
  end

  test "a task that is not claimed is refused, and nothing is recorded" do
    {task, [person, _other]} = task!()

    assert {:error, %Ash.Error.Invalid{} = error} = AshBpmn.release_task(task, reason: "away")
    assert Exception.message(error) =~ "must be claimed"

    {:ok, _} = AshBpmn.complete_task(task, outcome: :approved, actor: person)
    assert {:error, _} = AshBpmn.release_task(task, reason: "away")
    assert_raise Ash.Error.Invalid, fn -> AshBpmn.release_task!(task, reason: "away") end
    assert events(task, :task_released) == []
    assert reload(task).status == :completed
  end

  test "the release and its event commit together, and a reason is required" do
    {task, [holder, _other]} = task!()
    {:ok, _} = AshBpmn.claim_task(task, actor: holder)

    for opts <- [[], [reason: nil], [reason: ""], [reason: " \n"], [reason: :away]] do
      assert {:error, %ArgumentError{message: message}} =
               AshBpmn.release_task(task, [actor: holder] ++ opts)

      assert message =~ "needs a :reason"
    end

    FaultInjection.fail_event!(:task_released)
    assert {:error, _} = AshBpmn.release_task(task, reason: "away")
    assert reload(task).assignee_id == holder.id
  end

  test "the :release action refuses any caller but the engine" do
    {task, [holder, _other]} = task!()
    {:ok, claimed} = AshBpmn.claim_task(task, actor: holder)

    assert {:error, %Ash.Error.Invalid{} = error} = HumanTask.release(claimed)
    assert Exception.message(error) =~ "run by the engine"
    assert reload(task).status == :claimed
  end

  test "a release from a struct a delegation has moved past is refused by the action" do
    {task, [holder, other]} = task!()
    {:ok, claimed} = AshBpmn.claim_task(task, actor: holder)

    {:ok, _} =
      AshBpmn.delegate_task(task, to_principal: %{type: :user, id: other.id}, actor: holder)

    assert {:error, %Ash.Error.Invalid{}} =
             HumanTask.release(claimed, AshBpmn.Scope.engine(%AshBpmn.Scope{}))

    assert reload(task).assignee_id == other.id
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp task! do
    task =
      HumanTask.create!(%{
        node_id: "release_#{System.unique_integer([:positive])}",
        name: "Approve",
        subject_type: to_string(Subject),
        subject_id: Ash.UUID.generate()
      })

    people = for _ <- 1..2, do: %{id: Ash.UUID.generate()}

    for person <- people do
      TaskCandidate.create!(%{task_id: task.id, principal_type: :user, principal_id: person.id})
    end

    {task, people}
  end

  defp process_task! do
    key = "release_#{System.unique_integer([:positive])}"

    %{key: key, name: key, xml: File.read!("test/fixtures/access_request.bpmn")}
    |> Definition.create!()
    |> Definition.publish!()

    {:ok, subject} =
      Subject.create!(%{
        name: key,
        amount: 0,
        is_privileged: false,
        created_by_id: Ash.UUID.generate()
      })

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        process: key,
        subject: subject
      )

    HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read_one!()
  end

  defp reload(task), do: Ash.get!(HumanTask, task.id)

  defp events(task, kind) do
    ProcessEvent |> Ash.Query.filter(task_id == ^task.id and kind == ^kind) |> Ash.read!()
  end
end
