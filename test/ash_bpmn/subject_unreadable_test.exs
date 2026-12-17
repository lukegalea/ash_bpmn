# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SubjectUnreadableTest do
  @moduledoc """
  A read of the subject that fails is a failure, and not a process without a subject.

  Every step that reads the subject is asked the same two things: that nothing has moved while
  the record cannot be read, and that the process goes on as it should once it can.

  The steps run on real Oban jobs, because how many attempts there are is Oban's to say.
  """

  use AshBpmn.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  require Ash.Query

  alias AshBpmn.ApprovalTestSupport.ApprovalSubject
  alias AshBpmn.Scope
  alias AshBpmn.SubjectUnreadable

  alias AshBpmn.Test.{
    Definition,
    FailingRead,
    HumanTask,
    Instance,
    Invoker,
    ProcessEvent,
    Resolver,
    Subject,
    TimerJob,
    Token
  }

  alias AshBpmn.Triggers.Correlator

  @decider %{id: Resolver.role_member("approver")}

  setup do
    previous = Application.get_env(:ash_bpmn, :oban_testing)
    Application.put_env(:ash_bpmn, :oban_testing, nil)
    start_supervised!({Oban, repo: TestRepo, testing: :manual})
    Invoker.clear_calls()
    Resolver.clear_escalations()

    on_exit(fn ->
      Application.put_env(:ash_bpmn, :oban_testing, previous)
      Resolver.clear_escalations()
    end)
  end

  describe "AshBpmn.Subject.load/3" do
    test "a process about nothing has no subject" do
      assert load(nil, nil) == nil
      assert load(to_string(Subject), nil) == nil
    end

    test "a record that is not there is no subject" do
      assert load(to_string(Subject), Ash.UUID.generate()) == nil
    end

    test "a read that fails raises, and names the record and the cause" do
      subject = subject!()
      FailingRead.arm()

      error = assert_raise SubjectUnreadable, fn -> load(to_string(Subject), subject.id) end
      assert error.subject_type == to_string(Subject)
      assert error.subject_id == subject.id
      assert error.reason == %RuntimeError{message: "the read failed"}
      assert Exception.message(error) =~ subject.id
      assert Exception.message(error) =~ "could not be read: the read failed"
    end

    test "a statement the database refuses raises" do
      subject = subject!()
      TestRepo.query!("ALTER TABLE bpmn_test_subjects RENAME COLUMN amount TO amount_was")
      assert_raise SubjectUnreadable, fn -> load(to_string(Subject), subject.id) end
    end

    test "a module this application does not have raises" do
      assert_raise SubjectUnreadable, ~r/there is no such module/, fn ->
        load("Elixir.No.Such.Resource", Ash.UUID.generate())
      end
    end

    test "a module that is not a resource raises" do
      assert_raise SubjectUnreadable, fn -> load(to_string(Enum), Ash.UUID.generate()) end
    end

    test "a path that cannot be loaded is left out, and the rest is read" do
      subject = subject!(amount: 21)

      for path <- ["no_such_thing_at_all", "node_id", "name.node_id", "doubled_amount.node_id"] do
        assert %{amount: 21, doubled_amount: 42} =
                 load(to_string(Subject), subject.id, [path, "doubled_amount"])
      end
    end
  end

  describe "entering a node" do
    test "is tried again, and goes on once the record can be read" do
      FailingRead.arm(2)
      instance = start!(expiry_routing())

      assert %{failure: 1} = drain()
      assert Ash.reload!(instance).status == :running
      assert [%{status: :active}] = tokens(instance)
      assert [] = events(instance, :action_failed)

      assert %{failure: 1} = drain()
      drain_all(with_scheduled: true)
      assert [%{status: :open}] = tasks(instance)
    end

    test "fails the instance after the last attempt, and the event says why" do
      FailingRead.arm()
      instance = start!(expiry_routing())
      for _attempt <- 1..AshBpmn.Config.max_attempts(), do: drain()

      assert Ash.reload!(instance).status == :failed
      assert Enum.map(tokens(instance), & &1.status) == [:dead]
      assert [] = tasks(instance)

      assert [%{node_id: "Start_1", data: data}] = events(instance, :action_failed)
      assert data["error"] =~ "could not be read: the read failed"

      FailingRead.heal()
      assert {:ok, %{status: :running}} = AshBpmn.retry_instance(Ash.reload!(instance))
      drain_all()
      assert [%{status: :open}] = tasks(instance)
    end
  end

  describe "a person's decision" do
    test "on a task is refused, and the task stays open" do
      {instance, task} = open_task!()
      FailingRead.arm()

      assert {:error, %SubjectUnreadable{}} =
               AshBpmn.complete_task(task, outcome: "approved", actor: @decider)

      assert %{status: :open, outcome: nil} = Ash.reload!(task)
      assert Ash.get!(Token, task.token_id).status == :waiting
      assert [] = events(instance, :task_completed)
      assert [%{status: :scheduled}] = Ash.read!(TimerJob)

      FailingRead.heal()
      assert {:ok, _task} = AshBpmn.complete_task(task, outcome: "approved", actor: @decider)
      drain_all()
      assert Ash.reload!(instance).status == :completed
    end

    test "on a standalone approval is refused before the action it fires" do
      {task, approver} = approval!()
      decision = [outcome: :approved, actor: approver, execution_context: :live]
      FailingRead.arm()

      assert {:error, %SubjectUnreadable{}} = AshBpmn.decide(task, decision)
      assert %{status: :open, outcome: nil} = Ash.reload!(task)
      assert [] = Invoker.recorded_calls()

      FailingRead.heal()
      assert {:ok, %{status: :completed}} = AshBpmn.decide(task, decision)
      assert [{_, "handle_approved", _}] = Invoker.recorded_calls()
    end

    test "that fires nothing does not need the subject" do
      {task, approver} = approval!()
      FailingRead.arm()

      assert {:ok, %{outcome: "rejected"}} =
               AshBpmn.decide(task, outcome: :rejected, actor: approver)
    end
  end

  describe "a timer" do
    test "that expires a task is tried again, and then fails the instance on the record" do
      {instance, task} = open_task!()
      FailingRead.arm()

      assert %{failure: 1} = drain()
      assert Ash.reload!(task).status == :open
      assert Ash.reload!(instance).status == :running

      for _attempt <- 2..3, do: drain()
      assert Ash.reload!(instance).status == :failed
      assert %{status: :completed, outcome: "expired"} = Ash.reload!(task)
      assert [%{node_id: "Approve_1", data: data}] = events(instance, :action_failed)
      assert data["error"] =~ "the read failed"
    end

    test "that escalates is recorded and tried again, and asks the resolver nothing" do
      {task, _approver} = approval!()
      job = escalation(task)
      FailingRead.arm(1)

      assert {:error, message} = AshBpmn.Runtime.TimerWorker.perform(job)
      assert message =~ "the read failed"
      assert Resolver.escalations() == []

      assert [%{data: %{"error" => error}}] =
               ProcessEvent
               |> Ash.Query.filter(task_id == ^task.id and kind == :escalation_failed)
               |> Ash.read!()

      assert error =~ "the read failed"

      assert {:ok, :escalated} = AshBpmn.Runtime.TimerWorker.perform(job)
      assert Resolver.escalations() == [task.id]
    end

    test "is not moved by reschedule_timers/2" do
      # The expression has an answer for a subject that is not there, and must not give it here.
      moment = ~s|duration="= if subject.amount = 0 then duration(&quot;PT2H&quot;)|
      moment = moment <> ~s| else duration(&quot;PT9H&quot;)"|

      xml = String.replace(expiry_routing(), ~s(hours="8"), moment)
      subject = subject!()
      instance = start!(xml, subject)
      drain_all()
      [before] = Ash.read!(TimerJob)
      FailingRead.arm()

      assert {:error, %SubjectUnreadable{}} = reschedule(subject)
      assert Ash.read!(TimerJob) == [before]
      assert [] = events(instance, :timers_rescheduled)

      FailingRead.heal()
      assert {:ok, 0} = reschedule(subject)
      {:ok, subject} = Subject.update!(subject, %{amount: 1})
      assert {:ok, 1} = reschedule(subject)
    end
  end

  test "a recurring process does not start, and supersedes nothing" do
    definition = publish!(File.read!("test/fixtures/recurring_review.bpmn"))
    subject = subject!(created_by_id: Ash.UUID.generate())
    {:ok, first} = start(definition, subject)
    FailingRead.arm()

    assert {:error, %SubjectUnreadable{}} = start(definition, subject)
    assert [%{status: :running}] = Ash.read!(Instance)

    FailingRead.heal()
    assert {:ok, _second} = start(definition, subject)
    assert Ash.reload!(first).status == :superseded
  end

  test "a conditional catch stays parked and says why, and the other waiting processes are asked" do
    xml = File.read!("test/fixtures/conditional_catch.bpmn")
    subject = subject!()
    instances = for _ <- 1..2, do: start!(xml, subject)
    drain_all()
    Subject.update!(subject, %{amount: 5_000})
    FailingRead.arm(1)

    log = capture_log(fn -> changed!(subject) end)
    assert log =~ "AwaitFunding"
    assert log =~ "the read failed"
    drain_all()

    assert [parked] = Enum.filter(instances, &(Ash.reload!(&1).status == :running))
    assert [woken] = instances -- [parked]
    assert Ash.reload!(woken).status == :completed
    assert [] = events(woken, :condition_null)
    assert Enum.any?(tokens(parked), &(&1.node_id == "AwaitFunding" and &1.status == :waiting))

    assert [%{node_id: "AwaitFunding", data: data}] = events(parked, :condition_null)
    assert data["reason"] == "subject_unreadable"
    assert data["error"] =~ "the read failed"
    assert data["event_id"]

    changed!(subject)
    drain_all()
    assert Ash.reload!(parked).status == :completed
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp load(type, id, paths \\ []) do
    AshBpmn.Subject.load(%{subject_type: type, subject_id: id}, Scope.system(:advance), paths)
  end

  defp subject!(attrs \\ []) do
    {:ok, subject} =
      %{name: "s", amount: 0, is_privileged: false}
      |> Map.merge(Map.new(attrs))
      |> Subject.create!()

    subject
  end

  defp expiry_routing, do: File.read!("test/fixtures/expiry_routing.bpmn")

  defp publish!(xml) do
    key = "unreadable_#{System.unique_integer([:positive])}"
    %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()
  end

  defp start(definition, subject) do
    AshBpmn.start_instance(AshBpmn.Test.Domain,
      execution_context: :live,
      definition: definition,
      subject: subject
    )
  end

  defp start!(xml, subject \\ nil) do
    {:ok, instance} = xml |> publish!() |> start(subject || subject!())
    instance
  end

  defp open_task! do
    instance = start!(expiry_routing())
    drain_all()
    [task] = tasks(instance)
    {instance, task}
  end

  defp approval! do
    AshBpmn.ApprovalTestSupport.ensure_table!()
    creator_id = Ash.UUID.generate()
    subject = ApprovalSubject.create!(%{name: "a", created_by_id: creator_id})
    [task] = HumanTask |> Ash.Query.filter(subject_id == ^subject.id) |> Ash.read!()
    {task, %{id: Resolver.manager_of(creator_id)}}
  end

  defp escalation(task) do
    args = %{"task_id" => task.id, "kind" => "escalate"}
    %Oban.Job{args: Scope.to_job_args(Scope.system(:timer), args)}
  end

  defp reschedule(subject), do: AshBpmn.reschedule_timers(subject, domain: AshBpmn.Test.Domain)

  defp changed!(subject) do
    event = %{
      id: "evt-#{System.unique_integer([:positive])}",
      sequence: System.unique_integer([:positive]),
      occurred_at: DateTime.utc_now(),
      resource: "subject",
      action: :update,
      action_type: :update,
      record_id: subject.id,
      version: 2,
      actor: nil,
      tenant: nil,
      data: %{},
      changed: %{},
      metadata: %{}
    }

    {:ok, resources} = AshBpmn.Resources.for_domain(AshBpmn.Test.Domain)

    Correlator.dispatch_event(event, [], %{
      event_source: AshBpmn.Test.EventSource,
      resources: resources,
      scope: Scope.system(:sweep)
    })
  end

  # One attempt at every job there is, whenever it is due.
  defp drain, do: Oban.drain_queue(queue: AshBpmn.Config.queue(), with_scheduled: true)

  # What is due now and all that follows from it. The timers stay armed, and `with_scheduled`
  # brings forward the jobs Oban put off after a failure.
  defp drain_all(opts \\ []) do
    if opts[:with_scheduled] do
      TestRepo.update_all(from(j in Oban.Job, where: j.state == "retryable"),
        set: [state: "available", scheduled_at: DateTime.utc_now()]
      )
    end

    Oban.drain_queue(queue: AshBpmn.Config.queue(), with_recursion: true)
  end

  defp tasks(instance),
    do: HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()

  defp tokens(instance),
    do: Token |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()

  defp events(instance, kind) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == ^kind)
    |> Ash.read!()
  end
end
