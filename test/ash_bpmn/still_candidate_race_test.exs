# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.StillCandidateRaceTest do
  @moduledoc """
  What makes a person a candidate ends while they act, on committed rows and separate
  connections. The host is asked inside the act's transaction and after the engine's locks, so
  the end is either seen or waits for the act.
  """

  # async: false: its rows are committed and its connections are its own
  # (`Ecto.Adapters.SQL.Sandbox` in `:auto` mode), and the tables are emptied afterwards.
  use AshBpmn.CommittedCase, async: false

  require Ash.Query

  alias AshBpmn.Test.{
    Definition,
    HumanTask,
    Resolver,
    RowStandingResolver,
    Subject,
    TaskCandidate
  }

  setup do
    previous = Application.get_env(:ash_bpmn, :assignment_resolver)
    Application.put_env(:ash_bpmn, :assignment_resolver, RowStandingResolver)

    on_exit(fn ->
      Application.put_env(:ash_bpmn, :assignment_resolver, previous)
      Application.delete_env(:ash_bpmn, RowStandingResolver)
    end)

    row = subject!("in force")
    person = %{id: Ash.UUID.generate()}
    task = process_task!()

    TaskCandidate.create!(%{
      task_id: task.id,
      principal_type: :user,
      principal_id: person.id,
      basis: [%{"row" => row.id}]
    })

    %{row: row, person: person, task: task}
  end

  test "an end that commits while the act waits for the instance is seen", ctx do
    %{row: row, person: person, task: task} = ctx

    # Read without a lock of its own: what makes the end visible is that the host is asked
    # after the engine has its lock.
    [claimed] =
      in_turn(
        fn ->
          lock_instance!(task)
          end!(row)
        end,
        [fn -> AshBpmn.claim_task(task, actor: person) end]
      )

    assert {:error, %ArgumentError{message: message}} = claimed
    assert message =~ "the assignment has ended"
    assert Ash.get!(HumanTask, task.id).status == :open
  end

  for act <- [:claim, :complete, :delegate] do
    test "an end that comes after the answer waits until the #{act} has committed", ctx do
      %{row: row, person: person, task: task} = ctx
      ready!(unquote(act), task, person)

      Application.put_env(:ash_bpmn, RowStandingResolver, lock?: true, tell: self())
      acting = Task.async(fn -> act(unquote(act), task, person) end)
      assert_receive {:answered, pid}, 5_000

      ending =
        Task.async(fn ->
          end!(row)
          Ash.get!(HumanTask, task.id)
        end)

      await_waiting!(1)
      Application.put_env(:ash_bpmn, RowStandingResolver, lock?: true)
      send(pid, :go_on)

      assert {:ok, acted} = Task.await(acting)
      seen = Task.await(ending)
      assert {seen.status, seen.assignee_id} == {acted.status, acted.assignee_id}
    end
  end

  test "two escalations of a standalone task at once each keep the basis they add", ctx do
    %{person: person} = ctx

    task =
      HumanTask.create!(%{
        node_id: "standalone",
        name: "Approve",
        subject_type: to_string(Subject),
        subject_id: Ash.UUID.generate()
      })

    row =
      TaskCandidate.create!(%{
        task_id: task.id,
        principal_type: :user,
        principal_id: person.id,
        basis: [%{"from" => "the clause"}]
      })

    answers =
      in_turn(
        fn ->
          TestRepo.query!("SELECT 1 FROM bpmn_task_candidates WHERE id = $1 FOR UPDATE", [
            Ecto.UUID.dump!(row.id)
          ])
        end,
        for(from <- ["first", "second"], do: fn -> escalate(task, person, from) end)
      )

    assert answers == [{:ok, :escalated}, {:ok, :escalated}]

    assert Ash.get!(TaskCandidate, row.id).basis ==
             [%{"from" => "the clause"}, %{"from" => "first"}, %{"from" => "second"}]
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp escalate(task, person, from) do
    Resolver.set_escalate_result({:ok, [%{type: :user, id: person.id, basis: %{"from" => from}}]})

    AshBpmn.Runtime.TimerWorker.perform(%Oban.Job{
      args:
        AshBpmn.Scope.to_job_args(AshBpmn.Scope.system(:timer), %{
          "task_id" => task.id,
          "kind" => "escalate",
          "key" => from
        })
    })
  end

  defp ready!(:delegate, task, person), do: {:ok, _} = AshBpmn.claim_task(task, actor: person)
  defp ready!(_act, _task, _person), do: :ok

  defp act(:claim, task, person), do: AshBpmn.claim_task(task, actor: person)

  defp act(:complete, task, person),
    do: AshBpmn.complete_task(task, outcome: :rejected, actor: person)

  # To the same person: one row stands for both ends of the hand-over.
  defp act(:delegate, task, person),
    do: AshBpmn.delegate_task(task, to_principal: %{type: :user, id: person.id}, actor: person)

  defp end!(row) do
    TestRepo.query!("UPDATE bpmn_test_subjects SET name = 'ended' WHERE id = $1", [
      Ecto.UUID.dump!(row.id)
    ])
  end

  defp lock_instance!(task) do
    TestRepo.query!("SELECT 1 FROM bpmn_instances WHERE id = $1 FOR UPDATE", [
      Ecto.UUID.dump!(task.instance_id)
    ])
  end

  defp process_task! do
    key = "standing_race_#{System.unique_integer([:positive])}"

    %{key: key, name: key, xml: File.read!("test/fixtures/access_request.bpmn")}
    |> Definition.create!()
    |> Definition.publish!()

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        process: key,
        subject: subject!(key)
      )

    HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read_one!()
  end

  defp subject!(name) do
    {:ok, subject} =
      Subject.create!(%{
        name: name,
        amount: 0,
        is_privileged: false,
        created_by_id: Ash.UUID.generate()
      })

    subject
  end
end
