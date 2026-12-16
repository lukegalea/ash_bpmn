# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SweepLostJobTest do
  @moduledoc """
  The sweep hands on a step that has lost its job, and leaves every other step alone.

  A host puts the sweep on a cron, so it meets healthy steps far more often than stranded
  ones: queued behind others, running, waiting for a retry, snoozed. Each of those has a live
  job, and running it again from here would spend its attempts early. These run the production
  path, with jobs in `oban_jobs`, because inline mode has no job that is waiting.
  """

  use AshBpmn.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  require Ash.Query

  alias AshBpmn.Runtime.{AdvanceWorker, SweepWorker}

  alias AshBpmn.Test.{
    Definition,
    FaultInjection,
    HumanTask,
    Instance,
    Invoker,
    ProcessEvent,
    Token
  }

  @domain AshBpmn.Test.Domain
  @hour 3_600

  setup do
    previous = Application.get_env(:ash_bpmn, :oban_testing)
    Application.put_env(:ash_bpmn, :oban_testing, nil)
    start_supervised!({Oban, repo: TestRepo, testing: :manual})
    Invoker.clear_calls()

    on_exit(fn ->
      Application.put_env(:ash_bpmn, :oban_testing, previous)
      Invoker.clear_calls()
    end)
  end

  describe "a step with a job of its own is left alone, however often the sweep runs:" do
    for state <- ~w(available scheduled retryable executing) do
      test "#{state}, with the token still to be claimed" do
        {instance, token} = stranded_step!()
        job!(token, unquote(state))

        assert_left_alone(instance, token)
      end

      test "#{state}, with a claim older than claim_timeout" do
        {instance, token} = stranded_step!()
        claimed!(token, AshBpmn.Config.claim_timeout() + 60)
        job!(token, unquote(state))

        assert_left_alone(instance, token)
      end
    end

    test "a job that finds the token by where it stands, not by its id" do
      {instance, token} = stranded_step!()
      job!(token, "available", args: %{"token_id" => Ash.UUID.generate()})

      assert_left_alone(instance, token)
    end

    test "a token that has only just become active" do
      # Its job is inserted in the step that made it active, except for a retried instance's,
      # which follows a moment later.
      {instance, token} = stranded_step!(active_for: 0)

      assert_left_alone(instance, token)
    end

    test "a step of an instance that is not running" do
      {instance, token} = stranded_step!()

      TestRepo.query!("UPDATE bpmn_instances SET status = 'failed' WHERE id = $1", [
        uuid(instance)
      ])

      assert_left_alone(instance, token)
    end
  end

  describe "a step that has lost its job is handed on, once:" do
    for state <- ~w(completed discarded cancelled) do
      test "its last job is #{state}" do
        {instance, token} = stranded_step!()
        lost = job!(token, unquote(state))

        for _tick <- 1..3, do: assert({:ok, :swept} = sweep())

        assert [event] = recoveries(instance)
        assert event.token_id == token.id
        assert event.data["problem"] == "lost_job"
        assert event.data["active_for_seconds"] >= @hour

        assert [job] = Enum.reject(advance_jobs(instance), &(&1.id == lost.id))
        assert job.args["token_id"] == token.id
        assert {:ok, :advanced} = AdvanceWorker.perform(%{job | attempt: 1})
      end
    end

    test "there is no job at all" do
      {instance, _token} = stranded_step!()

      for _tick <- 1..3, do: assert({:ok, :swept} = sweep())

      assert [_once] = recoveries(instance)
      assert [_once] = advance_jobs(instance)
    end

    test "its worker went away with the claim, and nothing is left to take it back" do
      {instance, token} = stranded_step!()
      claimed!(token, AshBpmn.Config.claim_timeout() + 60)
      job!(token, "discarded")

      for _tick <- 1..3, do: assert({:ok, :swept} = sweep())

      assert [%{data: %{"problem" => "stale_claim"}}] = recoveries(instance)
      assert [_discarded, _recovery] = advance_jobs(instance)
      assert %{status: :active, attempts: 1} = Ash.reload!(token)
    end

    test "its worker went away an hour ago, and no Lifeline has said so" do
      {instance, token} = stranded_step!()
      claimed!(token, @hour + 60)
      job!(token, "executing", attempted_at: ago(@hour + 60))

      assert {:ok, :swept} = sweep()

      assert [%{data: %{"problem" => "stale_claim"}}] = recoveries(instance)
    end

    test "more instances are running than one batch holds" do
      definition = publish!("linear.bpmn")

      TestRepo.query!(
        """
        INSERT INTO bpmn_instances
          (id, definition_id, subject_type, subject_id, status, inserted_at, updated_at)
        SELECT gen_random_uuid(), $1, 'TestSubject', gen_random_uuid(), 'running', now(), now()
        FROM generate_series(1, 450)
        """,
        [uuid(definition)]
      )

      # Two batches and more, and a stranded step wherever its id falls in them.
      stranded = for _ <- 1..5, do: stranded_step!()

      assert {:ok, :swept} = sweep()
      for {instance, _token} <- stranded, do: assert([_once] = recoveries(instance))
    end
  end

  describe "a step after a human task" do
    test "is handed on with the outcome its job carried" do
      {instance, token} = decided!("approved")
      lose_jobs!(instance)
      stand_for!(token, @hour)

      assert {:ok, :swept} = sweep()

      assert [job] = live_jobs(instance)
      assert job.args["task_outcome"] == "approved"
      run_to_the_end!(instance)

      # Without it the gateway takes its default flow, which is the rejection.
      assert [_approved] = tokens_at(instance, "End_approved")
      assert tokens_at(instance, "End_rejected") == []
    end

    test "keeps its outcome when its worker went away with the claim" do
      {instance, token} = decided!("approved")
      lose_jobs!(instance)
      claimed!(token, AshBpmn.Config.claim_timeout() + 60)

      assert {:ok, :swept} = sweep()

      assert [%{args: %{"task_outcome" => "approved"}}] = live_jobs(instance)
    end

    test "made before tokens named the task's takes the outcome from its last job" do
      {instance, token} = decided!("approved")
      forget_the_task!(token)
      TestRepo.update_all(from(j in Oban.Job, []), set: [state: "discarded"])
      stand_for!(token, @hour)

      assert {:ok, :swept} = sweep()

      assert [%{args: %{"task_outcome" => "approved"}}] = live_jobs(instance)
    end

    test "whose outcome nothing remembers is reported once, and not handed on" do
      {instance, token} = decided!("approved")
      forget_the_task!(token)
      lose_jobs!(instance)
      stand_for!(token, @hour)

      for _tick <- 1..3, do: assert({:ok, :swept} = sweep())

      assert [event] = recoveries(instance)
      assert event.data["problem"] == "outcome_unknown"
      assert live_jobs(instance) == []
      assert Ash.reload!(token).status == :active
    end

    test "that expired is handed on as the expiry left it, with no outcome" do
      {instance, task} = awaiting_decision!()

      AshBpmn.Runtime.TimerWorker.perform(%Oban.Job{
        id: 1,
        attempt: 1,
        max_attempts: 3,
        args: %{"task_id" => task.id, "kind" => "expire", "domain" => to_string(@domain)}
      })

      [token] = tokens_at(instance, "MgrDecision")
      [expired] = live_jobs(instance)
      refute Map.has_key?(expired.args, "task_outcome")
      lose_jobs!(instance)
      stand_for!(token, @hour)

      assert {:ok, :swept} = sweep()

      assert [job] = live_jobs(instance)
      refute Map.has_key?(job.args, "task_outcome")
    end
  end

  describe "a sweep in which one step cannot be handed on" do
    test "hands on the others, says which failed, and does not report success" do
      stranded = for _ <- 1..3, do: stranded_step!()
      FaultInjection.fail_event!(:sweep_recovered)

      log =
        capture_log(fn ->
          assert {:error, message} = sweep()
          assert message =~ "1 "
        end)

      {failed, recovered} =
        Enum.split_with(stranded, fn {instance, _token} -> recoveries(instance) == [] end)

      assert [{instance, token}] = failed
      assert length(recovered) == 2
      assert log =~ instance.id
      assert log =~ token.id
      assert log =~ "injected fault"

      # The next one finds it as it was.
      assert advance_jobs(instance) == []
      assert {:ok, :swept} = sweep()
      assert [_once] = recoveries(instance)
    end
  end

  describe "a second sweep" do
    test "is not queued while one is waiting or running" do
      assert {:ok, %{conflict?: false, id: id}} = Oban.insert(SweepWorker.new(%{}))
      assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(SweepWorker.new(%{}))

      TestRepo.update_all(Oban.Job, set: [state: "executing"])
      assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(SweepWorker.new(%{}))
    end

    test "is queued when the last one has finished, or went away without saying so" do
      {:ok, %{id: first}} = Oban.insert(SweepWorker.new(%{}))
      TestRepo.update_all(Oban.Job, set: [state: "completed"])
      assert {:ok, %{conflict?: false, id: second}} = Oban.insert(SweepWorker.new(%{}))
      assert second != first

      TestRepo.update_all(Oban.Job, set: [state: "executing", inserted_at: ago(@hour)])
      assert {:ok, %{conflict?: false}} = Oban.insert(SweepWorker.new(%{}))
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp sweep, do: SweepWorker.perform(%Oban.Job{args: %{}})

  defp assert_left_alone(instance, token) do
    before = {Ash.reload!(token), advance_jobs(instance)}

    for _tick <- 1..3, do: assert({:ok, :swept} = sweep())

    assert recoveries(instance) == []
    assert {Ash.reload!(token), advance_jobs(instance)} == before
  end

  # A running instance with one token at its service task, and no job.
  defp stranded_step!(opts \\ []) do
    instance =
      Instance.create!(%{
        definition_id: publish!("linear.bpmn").id,
        subject_type: to_string(AshBpmn.Test.Subject),
        subject_id: Ash.UUID.generate(),
        execution_context: :live
      })

    token = Token.create!(%{instance_id: instance.id, node_id: "Service_1", status: :active})
    stand_for!(token, Keyword.get(opts, :active_for, @hour))
    {instance, Ash.reload!(token)}
  end

  defp publish!(fixture) do
    key = "lost_#{System.unique_integer([:positive])}"

    %{key: key, name: key, xml: File.read!("test/fixtures/#{fixture}")}
    |> Definition.create!()
    |> Definition.publish!()
  end

  # An access request waiting for the manager's decision. The decision's gateway approves on
  # `task.outcome = "approved"` and rejects by default.
  defp awaiting_decision! do
    {:ok, subject} =
      AshBpmn.Test.Subject.create!(%{
        name: "lost job",
        amount: 0,
        is_privileged: false,
        created_by_id: Ash.UUID.generate()
      })

    {:ok, instance} =
      AshBpmn.start_instance(@domain,
        execution_context: :live,
        definition: publish!("access_request.bpmn"),
        subject: subject
      )

    run_to_the_end!(instance)
    [task] = HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()
    {instance, task}
  end

  defp decided!(outcome) do
    {instance, task} = awaiting_decision!()

    {:ok, _} =
      AshBpmn.complete_task(task,
        outcome: String.to_existing_atom(outcome),
        actor: candidate_actor(task)
      )

    [token] = tokens_at(instance, "MgrDecision")
    {instance, token}
  end

  # Runs the instance's jobs until it has none.
  defp run_to_the_end!(instance) do
    for job <- live_jobs(instance) do
      TestRepo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "completed"])
      assert {:ok, _} = AdvanceWorker.perform(%{job | attempt: 1})
    end
    |> case do
      [] -> :ok
      _ran -> run_to_the_end!(instance)
    end
  end

  # What a token made by an earlier version looks like.
  defp forget_the_task!(token),
    do:
      TestRepo.query!("UPDATE bpmn_tokens SET parent_token_id = NULL WHERE id = $1", [uuid(token)])

  defp lose_jobs!(instance) do
    for job <- advance_jobs(instance), do: TestRepo.delete!(job)
  end

  defp job!(token, state, opts \\ []) do
    args = %{
      "instance_id" => token.instance_id,
      "token_id" => token.id,
      "node_id" => token.node_id
    }

    job =
      args
      |> Map.merge(Keyword.get(opts, :args, %{}))
      |> AdvanceWorker.new(queue: :bpmn)
      |> Oban.insert!()

    attempted_at = Keyword.get(opts, :attempted_at, if(state == "executing", do: ago(30)))

    TestRepo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: state, attempted_at: attempted_at]
    )

    job
  end

  defp claimed!(token, seconds) do
    TestRepo.query!(
      "UPDATE bpmn_tokens SET status = 'executing', attempts = 1, updated_at = $1 WHERE id = $2",
      [ago(seconds), uuid(token)]
    )
  end

  defp stand_for!(token, seconds) do
    TestRepo.query!("UPDATE bpmn_tokens SET updated_at = $1 WHERE id = $2", [
      ago(seconds),
      uuid(token)
    ])
  end

  defp advance_jobs(instance) do
    TestRepo.all(
      from(j in Oban.Job,
        where:
          j.worker == ^Oban.Worker.to_string(AdvanceWorker) and
            fragment("? @> ?", j.args, ^%{"instance_id" => instance.id}),
        order_by: j.id
      )
    )
  end

  defp live_jobs(instance), do: Enum.filter(advance_jobs(instance), &(&1.state == "available"))

  defp tokens_at(instance, node_id) do
    Token |> Ash.Query.filter(instance_id == ^instance.id and node_id == ^node_id) |> Ash.read!()
  end

  defp recoveries(instance) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == :sweep_recovered)
    |> Ash.read!()
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)
  defp uuid(record), do: Ecto.UUID.dump!(record.id)
end
