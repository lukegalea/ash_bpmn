# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExpiryRoutingErrorTest do
  @moduledoc """
  A task that expires where a condition on its own flows cannot be evaluated. That may pass, so
  the first attempts change nothing and ask again. After the last one the instance fails at the
  task and the process log says why.

  These run on real Oban jobs, because how many attempts there are is Oban's to say.
  """

  use AshBpmn.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshBpmn.Runtime.SweepWorker

  alias AshBpmn.Test.{
    Definition,
    HumanTask,
    Invoker,
    ProcessEvent,
    Resolver,
    Subject,
    TimerJob,
    Token
  }

  # Not a boolean while the amount is below ten: an error of the condition, not a `false`.
  @condition ~s(if subject.amount &gt;= 10 then task.outcome = "expired" else "unclear")
  @error "routing from Approve_1 on expiry failed: flow Flow_Expired: condition produced " <>
           ~s("unclear", which is not a boolean)

  setup do
    previous = Application.get_env(:ash_bpmn, :oban_testing)
    Application.put_env(:ash_bpmn, :oban_testing, nil)
    start_supervised!({Oban, repo: TestRepo, testing: :manual})
    Invoker.clear_calls()
    on_exit(fn -> Application.put_env(:ash_bpmn, :oban_testing, previous) end)
    start!()
  end

  test "an attempt that is not the last changes nothing", %{instance: instance, task: task} do
    assert %{failure: 1} = drain()
    assert %{failure: 1} = drain()

    assert Ash.reload!(instance).status == :running
    assert Ash.reload!(task).status == :open
    assert Ash.get!(Token, task.token_id).status == :waiting
    assert [] = events(instance, :action_failed)
    assert [] = events(instance, :task_expired)
  end

  test "a condition that can be evaluated again routes the expiry", ctx do
    assert %{failure: 1} = drain()
    ctx.subject |> Ash.Changeset.for_update(:update, %{amount: 10}) |> Ash.update!()
    drain()
    drain_all()

    assert Ash.reload!(ctx.instance).status == :completed
    assert [{_, "withdraw", _}] = Invoker.recorded_calls()
    assert [] = events(ctx.instance, :action_failed)
  end

  describe "after the last attempt" do
    setup do
      for _attempt <- 1..3, do: drain()
      :ok
    end

    test "the instance fails at the task, and the event says why", ctx do
      %{instance: instance, task: task} = ctx

      assert Ash.reload!(instance).status == :failed
      assert %{status: :completed, outcome: "expired"} = Ash.reload!(task)
      assert Ash.get!(Token, task.token_id).status == :dead

      assert [%{node_id: "Approve_1", token_id: token_id, data: data}] =
               events(instance, :action_failed)

      assert token_id == task.token_id
      assert data["reason"] == "max_attempts_exceeded"
      assert data["attempts"] == 3
      assert data["timer_kind"] == "expire"
      assert data["error"] == @error
    end

    test "the expiry is on record once, and no timer is left armed", ctx do
      assert [%{data: %{"key" => key}}] = events(ctx.instance, :task_expired)
      assert [%{data: %{"key" => ^key}}] = events(ctx.instance, :timer_fired)
      assert Enum.map(Ash.read!(TimerJob), & &1.status) == [:fired]
      assert [] = TestRepo.all(from(j in Oban.Job, where: j.state in ["scheduled", "retryable"]))
    end

    test "the recovery sweep opens no second task", ctx do
      TestRepo.query!("UPDATE bpmn_tokens SET updated_at = now() - interval '3 hours'")
      assert {:ok, :swept} = SweepWorker.perform(%Oban.Job{args: %{}})
      assert [_] = tasks(ctx.instance)
    end

    test "a retry asks again, with a new task and a new deadline", ctx do
      assert {:ok, %{status: :running}} = AshBpmn.retry_instance(Ash.reload!(ctx.instance))
      drain_all()

      assert [again] = Enum.reject(tasks(ctx.instance), &(&1.id == ctx.task.id))
      assert again.status == :open

      assert [%{args: args}] =
               TestRepo.all(from(j in Oban.Job, where: j.state == "scheduled"))

      assert args["task_id"] == again.id

      approver = %{id: Resolver.role_member("approver")}
      assert {:ok, _task} = AshBpmn.complete_task(again, outcome: "approved", actor: approver)
      drain_all()
      assert Ash.reload!(ctx.instance).status == :completed
    end
  end

  defp start! do
    xml =
      "test/fixtures/expiry_routing.bpmn"
      |> File.read!()
      |> String.replace(~s(task.outcome = "expired"), @condition)

    key = "expiry_error_#{System.unique_integer([:positive])}"
    definition = %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()
    {:ok, subject} = Subject.create!(%{name: "overdue", amount: 0, is_privileged: false})

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        definition: definition,
        subject: subject
      )

    drain_all()
    [task] = tasks(instance)
    %{instance: instance, task: task, subject: subject}
  end

  # Runs every job there is once, whenever it is due. Oban puts off a failed one, so each call is
  # one attempt.
  defp drain, do: Oban.drain_queue(queue: AshBpmn.Config.queue(), with_scheduled: true)

  # Runs what is due now and all that follows from it, and leaves the timers armed.
  defp drain_all, do: Oban.drain_queue(queue: AshBpmn.Config.queue(), with_recursion: true)

  defp tasks(instance),
    do: HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()

  defp events(instance, kind) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == ^kind)
    |> Ash.read!()
  end
end
