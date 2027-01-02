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
    test "an error is a refusal, in words" do
      {task, [person]} = task!(1)
      StandingResolver.stage(:answer, fn _ -> {:error, :assignment_ended} end)

      assert {:error, %ArgumentError{message: message}} = AshBpmn.claim_task(task, actor: person)
      assert message =~ "no longer qualifies"
      assert String.ends_with?(message, ": :assignment_ended")
      assert reload(task).status == :open
    end

    for {name, answer} <- [true: true, nil: nil, "{:ok, true}": {:ok, true}, false: false] do
      test "#{name} is no answer, and no consent" do
        {task, [person]} = task!(1)
        StandingResolver.stage(:answer, fn _ -> unquote(Macro.escape(answer)) end)

        error = assert_unchecked(AshBpmn.claim_task(task, actor: person), person, task)
        assert error.reason == {:answer, unquote(Macro.escape(answer))}
        assert reload(task).status == :open
      end
    end

    test "a failure is no answer about the person, and keeps its text to itself" do
      {task, [person]} = task!(1)
      failed = %RuntimeError{message: "directory exploded at 10.0.0.1"}

      for {ending, reason} <- [
            {fn _ -> raise failed end, failed},
            {fn _ -> {:error, failed} end, failed},
            {fn _ -> throw(:away) end, {:throw, :away}},
            {fn _ -> exit(:timeout) end, {:exit, :timeout}}
          ] do
        StandingResolver.stage(:answer, ending)

        for act <- [
              fn -> AshBpmn.claim_task(task, actor: person) end,
              fn -> AshBpmn.complete_task(task, outcome: :approved, actor: person) end,
              fn -> AshBpmn.still_candidate(task, user(person)) end
            ] do
          assert assert_unchecked(act.(), person, task).reason == reason
        end

        assert reload(task).status == :open
      end
    end

    test "a database error is there for a host that retries one" do
      {task, [person]} = task!(1)

      StandingResolver.stage(:answer, fn _ ->
        AshBpmn.TestRepo.query!("DO $$ BEGIN RAISE EXCEPTION 'x' USING ERRCODE = '40P01'; END $$")
      end)

      error = assert_unchecked(AshBpmn.claim_task(task, actor: person), person, task)
      assert %Postgrex.Error{postgres: %{code: :deadlock_detected}} = error.reason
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
      assert ctx.decisions == %{}
    end

    test "what the clauses were resolved from, so that they can be resolved again" do
      task = process_task!()
      [%{principal_id: manager}] = rows(task)
      StandingResolver.stage(:answer, &again/2)

      assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: manager})
      assert [{_candidacy, ctx}] = StandingResolver.asked()
      assert ctx.subject.id == ctx.instance.subject_id

      # Somebody the clause never named is refused by the same answer.
      other = %{id: Ash.UUID.generate()}
      candidate!(task, :user, other.id)
      assert {:error, %ArgumentError{}} = AshBpmn.still_candidate(task, user(other))
    end

    test "the subject with what the step declares it needs" do
      xml =
        "test/fixtures/access_request.bpmn"
        |> File.read!()
        |> String.replace(
          ~r/(<bpmn2:userTask id="ManagerApproval"[^>]*>\s*<bpmn2:extensionElements>)/,
          ~s(\\1<ash:load><ash:path name="doubled_amount"/></ash:load>)
        )

      task = process_task!(xml, 21)
      [%{principal_id: manager}] = rows(task)

      assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: manager})
      assert [{_candidacy, ctx}] = StandingResolver.asked()
      assert ctx.subject.doubled_amount == 42
    end

    test "who decided the earlier tasks of the instance" do
      task = process_task!()
      earlier = Ash.UUID.generate()

      done =
        HumanTask.create!(%{instance_id: task.instance_id, node_id: "Earlier", name: "Earlier"})

      candidate!(done, :user, earlier)

      AshBpmn.TestRepo.query!(
        "UPDATE bpmn_human_tasks SET status = 'completed', decided_by_id = $1, " <>
          "outcome = 'approved' WHERE id = $2",
        [Ecto.UUID.dump!(earlier), Ecto.UUID.dump!(done.id)]
      )

      [%{principal_id: manager}] = rows(task)
      assert {:ok, _} = AshBpmn.claim_task(task, actor: %{id: manager})
      assert [{_candidacy, %{decisions: decisions}}] = StandingResolver.asked()

      assert %{"Earlier" => %{decided_by_id: ^earlier, outcome: "approved"}} = decisions
      assert map_size(decisions) == 1
    end

    test "no subject when the record is gone, or its type names no module" do
      for type <- [to_string(Subject), "no.such.module"] do
        {task, [person]} = task!(1, %{subject_type: type})
        assert {:ok, _} = AshBpmn.claim_task(task, actor: person)
        {_candidacy, ctx} = List.last(StandingResolver.asked())
        assert ctx.subject == nil
      end
    end

    test "nothing, when the record could not be read: the act says to try again" do
      {task, [person]} = task!(1, %{subject_type: to_string(__MODULE__)})

      error = assert_unchecked(AshBpmn.claim_task(task, actor: person), person, task)
      assert %AshBpmn.SubjectUnreadable{} = error.reason
      assert StandingResolver.asked() == []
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
      assert %{instance: nil, candidate_specs: nil, routing: %{}, decisions: %{}} = ctx
      assert %ApprovalSubject{} = ctx.subject
      assert ctx.subject.id == task.subject_id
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

    test "an escalation's row, with its basis; a candidate it names again gains it" do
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
      assert event.data["basis_added"] == [original]

      rows =
        for id <- [original, added] do
          StandingResolver.stage(:answer, fn _ -> {:error, "no"} end)
          assert {:error, _} = AshBpmn.claim_task(task, actor: %{id: id})
          {%{candidates: [row]}, _ctx} = List.last(StandingResolver.asked())
          {row.source, row.basis}
        end

      assert rows == [
               clause: [%{"kind" => "role"}, %{"kind" => "escalation"}],
               escalation: [%{"kind" => "escalation"}]
             ]
    end

    test "an escalation that names a candidate whose row has no basis keeps that too" do
      task = approval!()
      person = Ash.UUID.generate()
      other = Ash.UUID.generate()
      for id <- [person, other], do: candidate!(task, :user, id)

      Resolver.set_escalate_result(
        {:ok,
         [
           %{type: :user, id: person, basis: %{"kind" => "escalation"}},
           %{type: :user, id: other}
         ]}
      )

      assert {:ok, :escalated} = escalate(task)
      assert [event] = events(task, :task_escalated)
      assert event.data["added"] == []
      assert event.data["basis_added"] == [person]

      bases = Map.new(rows(task), &{&1.principal_id, &1.basis})
      assert %{^person => [%{}, %{"kind" => "escalation"}], ^other => nil} = bases
      assert List.first(bases[person]) == %{}
    end

    test "an escalation gives nothing to a candidate the task excludes" do
      person = Ash.UUID.generate()
      task = create_task!(%{excluded_principal_ids: [person]})
      candidate!(task, :user, person, [%{"kind" => "role"}])
      added = Ash.UUID.generate()

      Resolver.set_escalate_result(
        {:ok,
         [
           %{type: :user, id: person, basis: %{"kind" => "escalation"}},
           %{type: :user, id: added, basis: %{"kind" => "escalation"}}
         ]}
      )

      assert {:ok, :escalated} = escalate(task)
      assert [%{"kind" => "role"}] = Enum.find(rows(task), &(&1.principal_id == person)).basis
    end

    test "a row's basis is the engine's to add to" do
      {task, [_person]} = task!(1)
      [row] = rows(task)

      assert {:error, %Ash.Error.Invalid{} = error} =
               TaskCandidate.add_basis(row, %{basis: [%{"kind" => "user"}]})

      assert Exception.message(error) =~ "run by the engine"
    end

    test "a principal whose type is a string is an undeclared answer" do
      StandingResolver.stage(:candidates, {:ok, [%{type: "user", id: Ash.UUID.generate()}]})
      assert_raise Ash.Error.Unknown, ~r/undeclared shape/, fn -> approval!() end
    end

    test "a clause whose basis is not a map is an undeclared answer" do
      malformed = [%{type: :user, id: Ash.UUID.generate(), basis: "role"}]
      StandingResolver.stage(:candidates, {:ok, malformed})
      assert_raise Ash.Error.Unknown, ~r/undeclared shape/, fn -> approval!() end
    end

    test "a fallback whose basis is not a map is an undeclared answer, and names nobody" do
      malformed = [%{type: :user, id: Ash.UUID.generate(), basis: "role"}]

      StandingResolver.stage(:fallback, {:ok, malformed})

      assert {[], %{"error" => message, "escalated" => false}} =
               AssignmentResolver.settle(StandingResolver, [], %{}, %{})

      assert message =~ "undeclared shape"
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
               %{principal_type: :user, principal_id: id, basis: [%{}, %{"b" => 1}]},
               %{principal_type: :team, principal_id: id, basis: [%{"a" => 1}]}
             ]
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  describe "asking without acting" do
    test "answers what an act would, whatever the task's status, and changes nothing" do
      {task, [holder, other]} = task!(2)
      {:ok, claimed} = AshBpmn.claim_task(task, actor: holder)
      refuse([holder.id])

      assert_refused(AshBpmn.still_candidate(claimed, user(holder), act: :complete), holder, task)
      assert AshBpmn.still_candidate(claimed, user(other)) == :ok
      assert List.last(StandingResolver.acts()) == {:claim, other.id}
      assert reload(task).assignee_id == holder.id
      assert [_claimed] = events(task, :task_claimed)
    end

    test "refuses somebody the task does not name, or excludes, without asking the host" do
      {task, [person]} = task!(1)
      stranger = %{id: Ash.UUID.generate()}

      assert {:error, %ArgumentError{message: message}} =
               AshBpmn.still_candidate(task, user(stranger))

      assert message =~ "is not a candidate"

      {task, [named]} = task!(1, %{excluded_principal_ids: [person.id]})
      candidate!(task, :user, person.id)
      assert {:error, %ArgumentError{}} = AshBpmn.still_candidate(task, user(person))
      assert StandingResolver.asked() == []
      assert AshBpmn.still_candidate(task, user(named)) == :ok
    end
  end

  defp user(person), do: %{type: :user, id: person.id}

  defp refuse(ids) do
    StandingResolver.stage(:answer, fn candidacy ->
      if candidacy.principal.id in ids, do: {:error, "the role has ended"}, else: :ok
    end)
  end

  # The step's clauses resolved again with what the callback is given.
  defp again(%{principal: principal}, ctx) do
    {:ok, people} = Resolver.candidates(ctx.candidate_specs, ctx)
    if Enum.any?(people, &(&1.id == principal.id)), do: :ok, else: {:error, "no longer named"}
  end

  defp rows(task), do: TaskCandidate |> Ash.Query.filter(task_id == ^task.id) |> Ash.read!()

  defp assert_unchecked(result, person, task) do
    assert {:error, %AshBpmn.CandidateUnchecked{} = error} = result

    assert Exception.message(error) ==
             "whether user #{person.id} still qualifies for task #{task.id} " <>
               "could not be checked; try again"

    error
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

  defp process_task!(xml \\ File.read!("test/fixtures/access_request.bpmn"), amount \\ 0) do
    key = "standing_#{System.unique_integer([:positive])}"

    %{key: key, name: key, xml: xml}
    |> Definition.create!()
    |> Definition.publish!()

    {:ok, subject} =
      Subject.create!(%{
        name: key,
        amount: amount,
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
