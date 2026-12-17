# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.RetryAfterTaskTest do
  @moduledoc """
  `AshBpmn.retry_instance/2` on a step that follows a human task goes on with what the person
  decided, or refuses and changes nothing.

  The outcome travels from the task to the next node in that node's job, so a retry that
  inserts a job of its own has to find it again. Both fixtures reject by default and approve
  on `task.outcome = "approved"`, so an approval that was forgotten shows as a rejection.

  These run the production path, with jobs in `oban_jobs`: where the outcome comes from
  depends on which of them Oban still has.
  """

  use AshBpmn.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshBpmn.Runtime.AdvanceWorker

  alias AshBpmn.Test.{
    Definition,
    FaultInjection,
    HumanTask,
    Invoker,
    ProcessEvent,
    Subject,
    Token
  }

  @domain AshBpmn.Test.Domain
  @last_attempt 10
  @week 7 * 24 * 3_600

  # A review and an automatic check run side by side and meet at one gateway, which runs once
  # for each: after the review with its outcome, and after the check with none.
  @review_and_check """
  <?xml version="1.0" encoding="UTF-8"?>
  <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                     xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
                     xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                     id="Definitions_review_and_check"
                     targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
    <bpmn2:process id="Process_review_and_check" name="Review and check" isExecutable="true">
      <bpmn2:startEvent id="Start"><bpmn2:outgoing>F1</bpmn2:outgoing></bpmn2:startEvent>
      <bpmn2:parallelGateway id="Fork">
        <bpmn2:incoming>F1</bpmn2:incoming>
        <bpmn2:outgoing>F2</bpmn2:outgoing>
        <bpmn2:outgoing>F3</bpmn2:outgoing>
      </bpmn2:parallelGateway>
      <bpmn2:userTask id="Review" name="Review">
        <bpmn2:extensionElements>
          <ash:taskConfig>
            <ash:candidates><ash:candidate kind="role" of="security_admin"/></ash:candidates>
            <ash:outcomes>
              <ash:outcome name="approved"/>
              <ash:outcome name="rejected"/>
            </ash:outcomes>
          </ash:taskConfig>
        </bpmn2:extensionElements>
        <bpmn2:incoming>F2</bpmn2:incoming>
        <bpmn2:outgoing>F4</bpmn2:outgoing>
      </bpmn2:userTask>
      <bpmn2:serviceTask id="Check" name="Check">
        <bpmn2:extensionElements><ash:taskConfig action="check"/></bpmn2:extensionElements>
        <bpmn2:incoming>F3</bpmn2:incoming>
        <bpmn2:outgoing>F5</bpmn2:outgoing>
      </bpmn2:serviceTask>
      <bpmn2:exclusiveGateway id="Decide" name="Approved?" default="F7">
        <bpmn2:incoming>F4</bpmn2:incoming>
        <bpmn2:incoming>F5</bpmn2:incoming>
        <bpmn2:outgoing>F6</bpmn2:outgoing>
        <bpmn2:outgoing>F7</bpmn2:outgoing>
      </bpmn2:exclusiveGateway>
      <bpmn2:endEvent id="Yes"><bpmn2:incoming>F6</bpmn2:incoming></bpmn2:endEvent>
      <bpmn2:endEvent id="No"><bpmn2:incoming>F7</bpmn2:incoming></bpmn2:endEvent>
      <bpmn2:sequenceFlow id="F1" sourceRef="Start" targetRef="Fork"/>
      <bpmn2:sequenceFlow id="F2" sourceRef="Fork" targetRef="Review"/>
      <bpmn2:sequenceFlow id="F3" sourceRef="Fork" targetRef="Check"/>
      <bpmn2:sequenceFlow id="F4" sourceRef="Review" targetRef="Decide"/>
      <bpmn2:sequenceFlow id="F5" sourceRef="Check" targetRef="Decide"/>
      <bpmn2:sequenceFlow id="F6" sourceRef="Decide" targetRef="Yes">
        <bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression" language="feel">task.outcome = "approved"</bpmn2:conditionExpression>
      </bpmn2:sequenceFlow>
      <bpmn2:sequenceFlow id="F7" sourceRef="Decide" targetRef="No"/>
    </bpmn2:process>
  </bpmn2:definitions>
  """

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

  describe "a gateway after a human task that failed, retried," do
    setup do: failed_decision!("approved")

    test "takes the flow the person chose and not its default", %{instance: instance} do
      assert {:ok, %{status: :running}} = AshBpmn.retry_instance(instance)
      run_to_the_end!(instance)

      assert [_approved] = tokens_at(instance, "End_approved")
      assert tokens_at(instance, "End_rejected") == []
      assert reload(instance).status == :completed
    end

    test "does so when it has failed and been retried before", %{instance: instance} do
      {:ok, _} = AshBpmn.retry_instance(instance)
      fail_at!(instance, "MgrDecision")

      {:ok, _} = AshBpmn.retry_instance(reload(instance))
      run_to_the_end!(instance)

      assert [_approved] = tokens_at(instance, "End_approved")
    end

    test "does so long after Oban has pruned its jobs", %{instance: instance} do
      prune!(instance)

      {:ok, _} = AshBpmn.retry_instance(instance)
      run_to_the_end!(instance)

      assert [_approved] = tokens_at(instance, "End_approved")
    end
  end

  test "a rejection is retried as a rejection" do
    %{instance: instance} = failed_decision!("rejected")

    {:ok, _} = AshBpmn.retry_instance(instance)
    assert [%{args: %{"task_outcome" => "rejected"}}] = live_jobs(instance)
    run_to_the_end!(instance)

    assert [_rejected] = tokens_at(instance, "End_rejected")
  end

  describe "a step after a task that expired" do
    setup do
      {instance, task} = awaiting_decision!()

      AshBpmn.Runtime.TimerWorker.perform(%Oban.Job{
        id: 1,
        attempt: 1,
        max_attempts: 3,
        args: %{"task_id" => task.id, "kind" => "expire", "domain" => to_string(@domain)}
      })

      %{instance: instance}
    end

    test "is retried with the outcome of the expiry", %{instance: instance} do
      fail_at!(instance, "MgrDecision")
      {:ok, _} = AshBpmn.retry_instance(reload(instance))

      assert [%{args: %{"task_outcome" => "expired"}}] = live_jobs(instance)
    end

    test "is so too when its first job named none, as an earlier version left it out", context do
      %{instance: instance} = context
      [job] = live_jobs(instance)

      TestRepo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [args: Map.delete(job.args, "task_outcome")]
      )

      fail_at!(instance, "MgrDecision")
      {:ok, _} = AshBpmn.retry_instance(reload(instance))

      assert [%{args: %{"task_outcome" => "expired"}}] = live_jobs(instance)
    end
  end

  describe "a token made before tokens named the one they came from" do
    setup do
      context = failed_decision!("approved")
      forget_the_task!(context.token)
      context
    end

    test "is retried with the outcome its first job carried", %{instance: instance} do
      {:ok, _} = AshBpmn.retry_instance(instance)
      assert [%{args: %{"task_outcome" => "approved"}}] = live_jobs(instance)
    end

    test "is not misled by the job of an earlier retry, which left the outcome out",
         %{instance: instance, token: token} do
      job_without_outcome!(token)

      {:ok, _} = AshBpmn.retry_instance(instance)
      assert [%{args: %{"task_outcome" => "approved"}}] = live_jobs(instance)
    end

    test "is refused when no job says, and nothing changes", %{instance: instance} do
      prune!(instance)
      assert_refused(instance, "MgrDecision comes after a human task")
    end

    test "is refused when only an earlier retry's job is left", context do
      %{instance: instance, token: token} = context
      prune!(instance)
      made_ago!(token, @week)
      job_without_outcome!(token)

      assert_refused(instance, "MgrDecision comes after a human task")
    end
  end

  describe "two branches that failed at one gateway" do
    setup do
      instance = review_and_check!()
      [after_check] = tokens_at(instance, "Decide")
      decide!(task_of(instance), :approved)
      [after_review] = tokens_at(instance, "Decide") -- [after_check]

      fail!(instance, after_check)
      # The second failure finds the instance failed already.
      fail!(instance, after_review)

      %{instance: reload(instance), after_check: after_check, after_review: after_review}
    end

    test "are retried each with its own outcome", %{instance: instance} do
      {:ok, _} = AshBpmn.retry_instance(instance)
      run_to_the_end!(instance)

      assert [_] = tokens_at(instance, "Yes")
      assert [_] = tokens_at(instance, "No")
      assert reload(instance).status == :completed
    end

    test "are retried after Oban has pruned their jobs, as only one had a task before it",
         %{instance: instance, after_check: after_check, after_review: after_review} do
      prune!(instance)
      {:ok, _} = AshBpmn.retry_instance(instance)

      assert %{after_check.id => nil, after_review.id => "approved"} ==
               Map.new(live_jobs(instance), &{&1.args["token_id"], &1.args["task_outcome"]})
    end

    test "are both left when one cannot be retried", context do
      forget_the_task!(context.after_review)
      prune!(context.instance)

      assert_refused(context.instance, "cannot be retried, and nothing was changed")
    end

    test "are both left when the second write fails", %{instance: instance} do
      # Each reactivation and its job are written in turn, so the second one's failure comes
      # after the instance, the first token and the first job.
      TestRepo.query!("""
      CREATE FUNCTION refuse_second_job() RETURNS trigger AS $$
      BEGIN
        IF (SELECT count(*) FROM oban_jobs WHERE state = 'available') >= 1 THEN
          RAISE EXCEPTION 'injected fault: the second job';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      TestRepo.query!("""
      CREATE TRIGGER refuse_second_job BEFORE INSERT ON oban_jobs
      FOR EACH ROW EXECUTE FUNCTION refuse_second_job()
      """)

      before = rows(instance)
      assert {:error, error} = AshBpmn.retry_instance(instance)
      assert Exception.message(error) =~ "injected fault"
      assert rows(instance) == before
    end
  end

  describe "an instance that was failed when it was read" do
    test "and has been retried since is not retried again" do
      %{instance: instance} = failed_decision!("approved")

      assert {:ok, _} = AshBpmn.retry_instance(instance)
      assert_refused(instance, "is running now and no longer failed")
    end

    test "and has finished since is not started again" do
      %{instance: instance} = failed_decision!("approved")
      {:ok, _} = AshBpmn.retry_instance(instance)
      run_to_the_end!(instance)

      assert_refused(instance, "is completed now and no longer failed")
    end
  end

  test "a refusal leaves a transaction of the caller's alone" do
    %{instance: instance, token: token} = failed_decision!("approved")
    forget_the_task!(token)
    prune!(instance)

    assert {:ok, {:error, "instance " <> _}} =
             TestRepo.transaction(fn ->
               refused = AshBpmn.retry_instance(instance)
               TestRepo.query!("SELECT 1")
               refused
             end)
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp assert_refused(instance, message) do
    before = rows(instance)
    assert {:error, error} = AshBpmn.retry_instance(instance)
    assert error =~ message
    assert rows(instance) == before
  end

  # Everything a retry writes.
  defp rows(instance) do
    {reload(instance), Token |> Ash.Query.filter(instance_id == ^instance.id) |> sorted(),
     ProcessEvent |> Ash.Query.filter(instance_id == ^instance.id) |> sorted(),
     advance_jobs(instance)}
  end

  defp sorted(query), do: query |> Ash.Query.sort(:id) |> Ash.read!() |> Enum.map(&plain/1)

  defp reload(instance), do: instance |> Ash.reload!() |> plain()

  defp plain(record), do: %{record | __metadata__: %{}}

  # The manager has decided, and the gateway after the task has failed for good.
  defp failed_decision!(outcome) do
    {instance, task} = awaiting_decision!()
    decide!(task, String.to_existing_atom(outcome))
    token = fail_at!(instance, "MgrDecision")
    %{instance: reload(instance), token: token}
  end

  defp awaiting_decision! do
    instance = start!(File.read!("test/fixtures/access_request.bpmn"))
    {instance, task_of(instance)}
  end

  defp review_and_check!, do: start!(@review_and_check)

  # Started, and run until a person is waited for -- or, past the check, until the gateway.
  defp start!(xml) do
    key = "retry_#{System.unique_integer([:positive])}"

    definition =
      %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()

    {:ok, subject} =
      Subject.create!(%{
        name: "retry",
        amount: 0,
        is_privileged: false,
        created_by_id: Ash.UUID.generate()
      })

    {:ok, instance} =
      AshBpmn.start_instance(@domain,
        execution_context: :live,
        definition: definition,
        subject: subject
      )

    run_to_the_end!(instance, except: "Decide")
    instance
  end

  defp task_of(instance) do
    [task] = HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()
    task
  end

  defp decide!(task, outcome),
    do: {:ok, _} = AshBpmn.complete_task(task, outcome: outcome, actor: candidate_actor(task))

  defp fail_at!(instance, node_id) do
    [token] = tokens_at(instance, node_id)
    fail!(instance, token)
  end

  # The token's own job, at its last attempt, with a fault in the step.
  defp fail!(instance, token) do
    [job] = Enum.filter(live_jobs(instance), &(&1.args["token_id"] == token.id))
    set_state!(job, "discarded")
    FaultInjection.fail_event!(:gateway_branch_taken)

    assert {:ok, :failed_permanently} =
             AdvanceWorker.perform(%{job | attempt: @last_attempt, max_attempts: @last_attempt})

    FaultInjection.clear()
    assert Ash.reload!(token).status == :dead
    token
  end

  # Runs the instance's jobs until it has none, but for those of the node `except:`.
  defp run_to_the_end!(instance, opts \\ []) do
    jobs = Enum.reject(live_jobs(instance), &(&1.args["node_id"] == opts[:except]))

    for job <- jobs do
      set_state!(job, "completed")
      assert {:ok, _} = AdvanceWorker.perform(%{job | attempt: 1})
    end

    if jobs != [], do: run_to_the_end!(instance, opts)
  end

  # What a token made by an earlier version looks like.
  defp forget_the_task!(token),
    do:
      TestRepo.query!("UPDATE bpmn_tokens SET parent_token_id = NULL WHERE id = $1", [uuid(token)])

  defp made_ago!(token, seconds) do
    TestRepo.query!("UPDATE bpmn_tokens SET inserted_at = $1 WHERE id = $2", [
      DateTime.add(DateTime.utc_now(), -seconds, :second),
      uuid(token)
    ])
  end

  defp prune!(instance) do
    for job <- advance_jobs(instance), do: TestRepo.delete!(job)
  end

  # What a retry used to insert.
  defp job_without_outcome!(token) do
    %{"instance_id" => token.instance_id, "token_id" => token.id, "node_id" => token.node_id}
    |> AdvanceWorker.new(queue: :bpmn)
    |> Oban.insert!()
    |> set_state!("discarded")
  end

  defp set_state!(job, state),
    do: TestRepo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])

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

  defp uuid(record), do: Ecto.UUID.dump!(record.id)
end
