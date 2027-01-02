# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.StillCandidateTest do
  @moduledoc """
  A host may be asked again, at each act on a task, whether the person still qualifies
  (`c:AshBpmn.AssignmentResolver.still_candidate/2`).
  """

  # async: false: it clears and fires the stored timer jobs (`AshBpmn.Runtime.Oban.TestJobs`),
  # one ETS table for the whole VM.
  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.ApprovalTestSupport.ApprovalSubject
  alias AshBpmn.AssignmentResolver
  alias AshBpmn.Runtime.Oban.TestJobs

  alias AshBpmn.Test.{
    Definition,
    HumanTask,
    ProcessEvent,
    Resolver,
    StandingResolver,
    Subject,
    TaskCandidate
  }

  setup do
    TestJobs.clear()
    AshBpmn.ApprovalTestSupport.ensure_table!()
    ScopedEnv.Test.put_env(:ash_bpmn, :assignment_resolver, StandingResolver)
    :ok
  end

  describe "every act on a task asks" do
    test "a claim, and is refused with the host's reason" do
      {task, [person]} = task!(1)
      refuse([person.id])

      assert_refused(AshBpmn.claim_task(task, actor: person), person, task)
      assert reload(task).status == :open
      assert events(task, :task_claimed) == []
      assert StandingResolver.acts() == [{:claim, person.id}]
    end

    test "the completion of an open task, which is not claimed on the way" do
      {task, [person]} = task!(1)
      refuse([person.id])

      assert_refused(
        AshBpmn.complete_task(task, outcome: :approved, actor: person),
        person,
        task
      )

      assert reload(task).status == :open
      assert events(task, :task_claimed) == []
      assert StandingResolver.acts() == [{:complete, person.id}]
    end

    test "the completion of a claimed task, by the person who holds it" do
      {task, [person]} = task!(1)
      {:ok, _} = AshBpmn.claim_task(task, actor: person)
      refuse([person.id])

      assert_refused(
        AshBpmn.complete_task(task, outcome: :approved, actor: person),
        person,
        task
      )

      assert %{status: :claimed, outcome: nil} = reload(task)
      assert events(task, :task_completed) == []
      assert List.last(StandingResolver.acts()) == {:complete, person.id}
    end

    test "a decision, which fires nothing when it is refused" do
      {task, [person]} = task!(1, %{on_complete: %{"approved" => "handle_approved"}})
      refuse([person.id])

      assert_refused(
        AshBpmn.decide(task, outcome: :approved, actor: person, execution_context: :live),
        person,
        task
      )

      assert reload(task).status == :open
    end

    test "a delegation, about the person handing over" do
      {task, [holder, delegate]} = task!(2)
      {:ok, _} = AshBpmn.claim_task(task, actor: holder)
      refuse([holder.id])

      assert_refused(delegate(task, holder, delegate), holder, task)
      assert reload(task).assignee_id == holder.id
      assert events(task, :task_delegated) == []
      assert List.last(StandingResolver.acts()) == {:delegate, holder.id}
    end

    test "a delegation, about the person receiving it" do
      {task, [holder, delegate]} = task!(2)
      {:ok, _} = AshBpmn.claim_task(task, actor: holder)
      refuse([delegate.id])

      assert_refused(delegate(task, holder, delegate), delegate, task)
      assert reload(task).assignee_id == holder.id
      assert Enum.take(StandingResolver.acts(), -2) == [delegate: holder.id, receive: delegate.id]
    end

    test "a delegation to a team, about the team" do
      team_id = Ash.UUID.generate()
      holder = %{id: Ash.UUID.generate()}
      task = create_task!()
      candidate!(task, :user, holder.id)
      candidate!(task, :team, team_id)
      {:ok, _} = AshBpmn.claim_task(task, actor: holder)
      refuse([team_id])

      assert {:error, %ArgumentError{message: message}} =
               AshBpmn.delegate_task(task,
                 to_principal: %{type: :team, id: team_id},
                 actor: holder
               )

      assert message =~ "team #{team_id} no longer qualifies"
      {candidacy, _ctx} = List.last(StandingResolver.asked())
      assert candidacy.principal == %{type: :team, id: team_id}
    end

    test "and a person who qualifies passes each of them" do
      {task, [holder, delegate]} = task!(2)

      assert {:ok, _} = AshBpmn.claim_task(task, actor: holder)
      assert {:ok, _} = delegate(task, holder, delegate)

      assert {:ok, %{status: :completed}} =
               AshBpmn.complete_task(task, outcome: :approved, actor: delegate)

      assert StandingResolver.acts() == [
               claim: holder.id,
               delegate: holder.id,
               receive: delegate.id,
               complete: delegate.id
             ]
    end
  end

  describe "the answer" do
    for {name, answer, words} <- [
          {"an error", {:error, :directory_unavailable}, ":directory_unavailable"},
          {"true", true, "answered true, not :ok"},
          {"nil", nil, "answered nil, not :ok"},
          {"{:ok, true}", {:ok, true}, "answered {:ok, true}, not :ok"},
          {"false", false, "answered false, not :ok"}
        ] do
      test "#{name} is a refusal, in words" do
        {task, [person]} = task!(1)
        StandingResolver.stage(:answer, fn _ -> unquote(Macro.escape(answer)) end)

        assert {:error, %ArgumentError{message: message}} =
                 AshBpmn.claim_task(task, actor: person)

        assert message =~ "no longer qualifies"
        assert message =~ unquote(words)
        assert reload(task).status == :open
      end
    end

    test "an exception as the reason is given in its own words" do
      {task, [person]} = task!(1)
      StandingResolver.stage(:answer, fn _ -> {:error, %RuntimeError{message: "gone home"}} end)

      assert {:error, %ArgumentError{message: message}} = AshBpmn.claim_task(task, actor: person)
      assert String.ends_with?(message, ": gone home")
    end

    test "a raise, a throw and an exit are refusals" do
      {task, [person]} = task!(1)

      for {ending, words} <- [
            {fn _ -> raise "directory exploded" end, "raised: directory exploded"},
            {fn _ -> throw(:away) end, "ended by throw: :away"},
            {fn _ -> exit(:timeout) end, "ended by exit: :timeout"}
          ] do
        StandingResolver.stage(:answer, ending)

        assert {:error, %ArgumentError{message: message}} =
                 AshBpmn.claim_task(task, actor: person)

        assert message =~ words
        assert reload(task).status == :open
      end
    end

    test "is not asked for when the engine's own check refuses, and cannot admit" do
      {task, [person]} = task!(1)
      outsider = %{id: Ash.UUID.generate()}

      assert {:error, %ArgumentError{message: message}} =
               AshBpmn.claim_task(task, actor: outsider)

      assert message =~ "not a candidate"

      {:ok, _} = AshBpmn.claim_task(task, actor: person)
      assert {:error, _} = AshBpmn.complete_task(task, outcome: :approved, actor: outsider)
      assert StandingResolver.acts() == [{:claim, person.id}]
    end
  end

  describe "a host without the callback" do
    test "acts on the rows alone" do
      ScopedEnv.Test.put_env(:ash_bpmn, :assignment_resolver, Resolver)
      {task, [holder, delegate]} = task!(2)

      assert {:ok, _} = AshBpmn.claim_task(task, actor: holder)
      assert {:ok, _} = delegate(task, holder, delegate)
      assert {:ok, _} = AshBpmn.complete_task(task, outcome: :approved, actor: delegate)
      assert StandingResolver.asked() == []
    end
  end

  describe "what the host is told" do
    test "the basis of every answer that named the person, from a process's task" do
      person = Ash.UUID.generate()
      other = Ash.UUID.generate()

      StandingResolver.stage(
        :candidates,
        {:ok,
         [
           %{type: :user, id: person, basis: %{kind: "role", role: "approver"}},
           %{type: :user, id: other, basis: %{kind: "user"}},
           %{type: :user, id: person, basis: %{kind: "manager"}}
         ]}
      )

      task = process_task!()
      assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: person})

      assert [{candidacy, ctx}] = StandingResolver.asked()
      assert candidacy.task.id == task.id

      assert candidacy.candidates == [
               %{
                 type: :user,
                 id: person,
                 basis: [%{"kind" => "role", "role" => "approver"}, %{"kind" => "manager"}],
                 source: :clause
               }
             ]

      assert ctx.instance.id == task.instance_id
      assert [%{"kind" => "manager_of", "of" => "subject.created_by_id"}] = ctx.candidate_specs
      assert is_map(ctx.routing)
    end

    test "the basis, from a standalone approval" do
      person = Ash.UUID.generate()

      StandingResolver.stage(
        :candidates,
        {:ok,
         [
           %{type: :user, id: person, basis: %{"kind" => "role"}},
           %{type: :user, id: person, basis: %{"kind" => "user"}}
         ]}
      )

      task = approval!()
      assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: person})

      assert [{%{candidates: [row]}, ctx}] = StandingResolver.asked()
      assert row.basis == [%{"kind" => "role"}, %{"kind" => "user"}]
      assert %{instance: nil, candidate_specs: nil, routing: %{}} = ctx
    end

    test "a row with no basis says so, and where it came from" do
      {task, [person]} = task!(1)
      assert {:ok, _} = AshBpmn.claim_task(task, actor: person)

      assert [{%{candidates: [row]}, _ctx}] = StandingResolver.asked()
      assert row == %{type: :user, id: person.id, basis: nil, source: :clause}
    end

    test "only the rows that name the person or one of their teams" do
      team_id = Ash.UUID.generate()
      person = %{id: Ash.UUID.generate(), team_ids: [team_id]}
      task = create_task!()
      candidate!(task, :team, team_id, [%{"kind" => "team"}])
      candidate!(task, :user, Ash.UUID.generate())

      assert {:ok, _} = AshBpmn.claim_task(task, actor: person)
      assert [{%{candidates: [row]}, _ctx}] = StandingResolver.asked()
      assert %{type: :team, id: ^team_id, basis: [%{"kind" => "team"}]} = row
    end

    test "a fallback's row, with its basis" do
      person = Ash.UUID.generate()
      StandingResolver.stage(:candidates, {:ok, []})

      StandingResolver.stage(
        :fallback,
        {:ok, [%{type: :user, id: person, basis: %{"kind" => "operator"}}]}
      )

      for task <- [approval!(), process_task!()] do
        assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: person})
        {%{candidates: [row]}, _ctx} = List.last(StandingResolver.asked())
        assert %{source: :fallback, basis: [%{"kind" => "operator"}]} = row
      end
    end

    test "an escalation's row, with its basis; a candidate it names again keeps their row" do
      original = Ash.UUID.generate()
      added = Ash.UUID.generate()

      StandingResolver.stage(
        :candidates,
        {:ok, [%{type: :user, id: original, basis: %{"kind" => "role"}}]}
      )

      task = approval!()

      Resolver.set_escalate_result(
        {:ok,
         [
           %{type: :user, id: original, basis: %{"kind" => "escalation"}},
           %{type: :user, id: added, basis: %{"kind" => "escalation"}}
         ]}
      )

      assert {:ok, :escalated} = escalate(task)
      # A retry of the same firing writes nothing twice.
      assert {:ok, :escalated} = escalate(task)

      assert [event] = events(task, :task_escalated)
      assert event.data["added"] == [%{"type" => "user", "id" => added}]
      assert event.data["already_candidates"] == [original]

      rows =
        for id <- [original, added] do
          StandingResolver.stage(:answer, fn _ -> {:error, "no"} end)
          assert {:error, _} = AshBpmn.claim_task(task, actor: %{id: id})
          {%{candidates: [row]}, _ctx} = List.last(StandingResolver.asked())
          {row.source, row.basis}
        end

      assert rows == [
               clause: [%{"kind" => "role"}],
               escalation: [%{"kind" => "escalation"}]
             ]
    end

    test "an escalation whose basis is not a map is an undeclared answer" do
      task = approval!()

      Resolver.set_escalate_result(
        {:ok, [%{type: :user, id: Ash.UUID.generate(), basis: "role"}]}
      )

      assert {:error, message} = escalate(task)
      assert message =~ "undeclared shape"
    end

    test "no rows, for a holder whose rows the host has removed" do
      {task, [person]} = task!(1)
      {:ok, _} = AshBpmn.claim_task(task, actor: person)

      TaskCandidate
      |> Ash.Query.filter(task_id == ^task.id)
      |> Ash.read!()
      |> Enum.each(&TaskCandidate.destroy!/1)

      assert {:ok, _} = AshBpmn.complete_task(task, outcome: :approved, actor: person)
      {candidacy, _ctx} = List.last(StandingResolver.asked())
      assert %{act: :complete, candidates: []} = candidacy
    end
  end

  describe "candidate_rows/1" do
    test "one row for each principal; a user and a team of one id stay two" do
      id = Ash.UUID.generate()

      assert AssignmentResolver.candidate_rows([
               %{type: :user, id: id},
               %{type: :team, id: id, basis: %{"a" => 1}},
               %{type: :user, id: id, basis: %{"b" => 1}},
               %{type: :user, id: id, basis: %{"b" => 1}}
             ]) == [
               %{principal_type: :user, principal_id: id, basis: [%{"b" => 1}]},
               %{principal_type: :team, principal_id: id, basis: [%{"a" => 1}]}
             ]
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp refuse(ids) do
    StandingResolver.stage(:answer, fn candidacy ->
      if candidacy.principal.id in ids, do: {:error, "the role has ended"}, else: :ok
    end)
  end

  defp assert_refused(result, person, task) do
    assert {:error, %ArgumentError{message: message}} = result

    assert message ==
             "user #{person.id} no longer qualifies for task #{task.id}: the role has ended"
  end

  defp delegate(task, from, to),
    do: AshBpmn.delegate_task(task, to_principal: %{type: :user, id: to.id}, actor: from)

  defp task!(count, attrs \\ %{}) do
    task = create_task!(attrs)
    people = for _ <- 1..count, do: %{id: Ash.UUID.generate()}
    Enum.each(people, &candidate!(task, :user, &1.id))
    {task, people}
  end

  defp create_task!(attrs \\ %{}) do
    HumanTask.create!(
      Map.merge(
        %{
          node_id: "standing_#{System.unique_integer([:positive])}",
          name: "Approve",
          subject_type: to_string(Subject),
          subject_id: Ash.UUID.generate()
        },
        attrs
      )
    )
  end

  defp candidate!(task, type, id, basis \\ nil) do
    TaskCandidate.create!(%{
      task_id: task.id,
      principal_type: type,
      principal_id: id,
      basis: basis
    })
  end

  defp approval! do
    subject =
      ApprovalSubject.create!(%{
        name: "standing_#{System.unique_integer([:positive])}",
        created_by_id: Ash.UUID.generate()
      })

    HumanTask |> Ash.Query.filter(subject_id == ^subject.id) |> Ash.read_one!()
  end

  defp process_task! do
    key = "standing_#{System.unique_integer([:positive])}"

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

  defp escalate(task) do
    AshBpmn.Runtime.TimerWorker.perform(%Oban.Job{
      args:
        AshBpmn.Scope.to_job_args(AshBpmn.Scope.system(:timer), %{
          "task_id" => task.id,
          "kind" => "escalate"
        })
    })
  end

  defp reload(task), do: Ash.get!(HumanTask, task.id)

  defp events(task, kind) do
    ProcessEvent |> Ash.Query.filter(task_id == ^task.id and kind == ^kind) |> Ash.read!()
  end
end
