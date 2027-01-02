# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.LockOrderTest do
  @moduledoc """
  The host's lock first, the instance after it, and everything else after that
  (`AshBpmn.LockOrder`), on committed rows and separate connections.

  Each case is two writers that meet on one row. The host takes a lock of its own with every
  write to a definition, an instance or a task (`AshBpmn.Test.Audited`), as one whose audit log
  is written in order does. The first writer is the host: it has already written something, so
  it holds that lock, and calls the engine. The second is the engine on its own. Both wait for
  the lock before either gets it, in that order.

  Without `:host_lock` the engine takes its row first and the two want what the other holds:
  Postgres ends one of them with `40P01`. Every case is run both ways.
  """

  use AshBpmn.CommittedCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias AshBpmn.Runtime.{AdvanceWorker, SweepWorker}
  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Scope
  alias AshBpmn.TenantTest
  alias AshBpmn.Test.{Audited, Definition, HumanTask, Instance, Invoker, Subject, Token}
  alias AshBpmn.Triggers

  @domain AshBpmn.Test.Domain
  @acme "9f0f7c1e-5a0c-4b0e-9d53-0d1f3f1f0a11"

  setup do
    Invoker.set_result(:ok)
    TestJobs.clear()

    on_exit(fn ->
      Invoker.set_result(:ok)
      TestJobs.clear()
    end)
  end

  for {name, case} <- [
        {"completing a task, and the instance cancelled", :complete},
        {"cancelling a parent, and its child cancelled", :cancel_tree},
        {"a token's step, and the instance cancelled", :advance},
        {"a recurring start, and another for the same key", :recurrence},
        {"discarding a draft, and the draft published", :discard},
        {"restarting an instance, and its task completed", :restart},
        {"the trigger sweep, and a transaction that takes its lock", :trigger_sweep}
      ] do
    describe name do
      @describetag case: case

      test "take their locks in one order", %{case: case} do
        {first, second, settled} = scenario(case)
        Application.put_env(:ash_bpmn, :host_lock, {Audited, :lock!, [self()]})
        Audited.on()

        results = in_turn(&Audited.lock!/0, [first, second])

        refute deadlock?(results), inspect(results)
        settled.(results)
      end

      test "deadlock on a host that takes a lock and does not say so", %{case: case} do
        {first, second, _settled} = scenario(case)
        Audited.on()

        # The sweep records what ended its transaction on the dispatch instead of raising it.
        log =
          capture_log(fn ->
            send(self(), {:results, in_turn(&Audited.lock!/0, [first, second])})
          end)

        assert_received {:results, results}
        assert deadlock?([log | results])
      end
    end
  end

  describe "the engine's own order, with no host lock at all" do
    # What a host's generated migrations have, and the tables here do not.
    setup do
      TestRepo.query!("""
      ALTER TABLE bpmn_process_events ADD CONSTRAINT lock_order_instance_fkey
      FOREIGN KEY (instance_id) REFERENCES bpmn_instances (id)
      """)

      on_exit(fn ->
        TestRepo.query!(
          "ALTER TABLE bpmn_process_events DROP CONSTRAINT lock_order_instance_fkey"
        )
      end)
    end

    test "a claim and a completion of one task" do
      instance = start_review!()
      [task] = tasks_of(instance)
      actor = candidate!(task)

      [claim, complete] =
        in_turn(fn -> lock_row!("bpmn_human_tasks", task.id) end, [
          fn -> AshBpmn.claim_task(task, actor: actor) end,
          fn -> AshBpmn.complete_task(task, outcome: :approved, actor: actor) end
        ])

      assert {:ok, %{status: :claimed}} = claim
      assert {:ok, %{status: :completed}} = complete
    end

    test "a claim taken back by the sweep, and the slow worker's own step" do
      {instance, token} = parked_at_service!()
      args = %{"instance_id" => instance.id, "token_id" => token.id, "node_id" => token.node_id}
      test = self()

      # The worker is slow in the host's action: its claim has gone stale by the time the
      # action returns.
      Invoker.set_result(fn ->
        send(test, {:in_action, self()})

        receive do
          :return -> :ok
        end
      end)

      worker = Task.async(fn -> advance(args) end)
      assert_receive {:in_action, action}, 5_000
      make_stale!(token)

      [swept, :ok] =
        in_turn(fn -> lock_row!("bpmn_tokens", token.id) end, [
          fn -> SweepWorker.perform(%Oban.Job{args: %{}}) end,
          fn ->
            Invoker.set_result(:ok)
            send(action, :return)
            ref = Process.monitor(worker.pid)
            assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 30_000
            :ok
          end
        ])

      assert {:ok, :claim_lost} = Task.await(worker)
      assert {:ok, :swept} = swept
      assert reload(instance).status == :completed
    end
  end

  describe "AshBpmn.LockOrder" do
    test "the host's function is given the tenant, and then its own arguments" do
      Application.put_env(:ash_bpmn, :host_lock, {Audited, :lock!, [self()]})

      assert :ok = AshBpmn.LockOrder.host_lock!("acme")
      assert_received {:host_lock, "acme"}
    end

    test "a task of no instance takes it too, before anything is read" do
      actor = %{id: Ash.UUID.generate()}

      task =
        HumanTask.create!(%{
          node_id: key(),
          name: "Approve",
          subject_type: to_string(Subject),
          subject_id: Ash.UUID.generate()
        })

      Application.put_env(:ash_bpmn, :host_lock, {Audited, :lock!, [self()]})

      assert {:error, %ArgumentError{}} = AshBpmn.claim_task(task, actor: actor)
      assert_received {:host_lock, nil}
    end

    test "nothing is taken when nothing is configured" do
      assert :ok = AshBpmn.LockOrder.host_lock!("acme")
    end

    test "every row lock and advisory lock in the package is in a module that keeps the order" do
      locking =
        for path <- Path.wildcard("lib/**/*.ex"),
            File.read!(path) =~ ~r/Ash\.Query\.lock\(|pg_advisory_xact_lock\(/,
            do: path

      # `CallTree`, `LiveTokens`, `MultiInstance`, `AdvanceWorker`, `TimerWorker` and the recovery
      # sweep lock inside a step, which has taken the host's lock and the instance's, if there is
      # one. The others take the host's themselves.
      assert Enum.sort(locking) == [
               "lib/ash_bpmn/resources/definition.ex",
               "lib/ash_bpmn/runtime/advance_worker.ex",
               "lib/ash_bpmn/runtime/call_tree.ex",
               "lib/ash_bpmn/runtime/live_tokens.ex",
               "lib/ash_bpmn/runtime/multi_instance.ex",
               "lib/ash_bpmn/runtime/recurrence.ex",
               "lib/ash_bpmn/runtime/step.ex",
               "lib/ash_bpmn/runtime/sweep_worker.ex",
               "lib/ash_bpmn/runtime/timer_worker.ex",
               "lib/ash_bpmn/triggers/sweep_worker.ex"
             ]
    end
  end

  # ── the cases ────────────────────────────────────────────────────────────

  defp scenario(:complete) do
    instance = start_review!()
    [task] = tasks_of(instance)
    actor = candidate!(task)

    {fn -> audited(fn -> AshBpmn.cancel_instance(instance) end) end,
     fn -> AshBpmn.complete_task(task, outcome: :approved, actor: actor) end,
     fn [cancelled, completed] ->
       assert {:ok, {:ok, %{status: :cancelled}}} = cancelled
       assert {:error, _} = completed
       assert reload(task).status == :cancelled
     end}
  end

  defp scenario(:cancel_tree) do
    child_key = key()
    publish!(review_xml(), child_key)

    parent =
      "test/fixtures/call_parent.bpmn"
      |> File.read!()
      |> String.replace("CHILD_KEY", child_key)
      |> publish!()
      |> start!()

    [child] = Instance |> Ash.Query.filter(parent_instance_id == ^parent.id) |> Ash.read!()

    {fn -> audited(fn -> AshBpmn.cancel_instance(child) end) end,
     fn -> AshBpmn.cancel_instance(parent) end,
     fn [first, second] ->
       assert {:ok, {:ok, %{status: :cancelled}}} = first
       assert {:ok, %{status: :cancelled}} = second
       assert reload(child).status == :cancelled
     end}
  end

  defp scenario(:advance) do
    definition = publish!(review_xml())
    Invoker.set_result({:error, "down"})
    assert_raise RuntimeError, fn -> start!(definition) end
    Invoker.set_result(:ok)

    [instance] = Instance |> Ash.Query.filter(definition_id == ^definition.id) |> Ash.read!()

    [token] =
      Token |> Ash.Query.filter(instance_id == ^instance.id and status == :active) |> Ash.read!()

    args = %{"instance_id" => instance.id, "token_id" => token.id, "node_id" => token.node_id}

    {fn -> audited(fn -> AshBpmn.cancel_instance(instance) end) end, fn -> advance(args) end,
     fn [cancelled, advanced] ->
       assert {:ok, {:ok, %{status: :cancelled}}} = cancelled
       assert {:ok, :claim_lost} = advanced
       assert tasks_of(instance) == []
     end}
  end

  defp scenario(:recurrence) do
    definition = publish!(File.read!("test/fixtures/recurring_review.bpmn"))
    subject = subject!()

    {fn -> audited(fn -> start(definition, subject) end) end,
     fn -> start(definition, subject) end,
     fn [{:ok, {:ok, first}}, {:ok, second}] ->
       assert reload(first).status == :superseded
       assert reload(second).status == :running
     end}
  end

  defp scenario(:discard) do
    draft = draft!(review_xml(), key())

    {fn -> Definition.publish(draft) end, fn -> Definition.discard(draft) end,
     fn [published, discarded] ->
       assert {:ok, %{status: :published}} = published
       assert {:error, %Ash.Error.Invalid{}} = discarded
       assert reload(draft).status == :published
     end}
  end

  defp scenario(:restart) do
    definition = publish!(review_xml())
    instance = start!(definition)
    [task] = tasks_of(instance)
    actor = candidate!(task)

    {fn -> audited(fn -> AshBpmn.complete_task(task, outcome: :approved, actor: actor) end) end,
     fn -> AshBpmn.restart_instance(instance) end,
     fn [completed, restarted] ->
       assert {:ok, {:ok, %{status: :completed}}} = completed
       assert {:error, refused} = restarted
       assert refused =~ "is completed, and a restart moves work that is still running"
       assert reload(task).status == :completed
     end}
  end

  defp scenario(:trigger_sweep) do
    start_trigger_fixture!()

    {fn -> audited(fn -> Triggers.SweepWorker.lock_tenant(TestRepo, @acme) end) end,
     fn -> Triggers.SweepWorker.perform(%Oban.Job{args: %{"tenant" => @acme}}) end,
     fn [first, swept] ->
       assert {:ok, :ok} = first
       assert :ok = swept
       assert_received {:host_lock, @acme}
       assert [%{status: :started}] = Ash.read!(TenantTest.Dispatch, tenant_opts())
     end}
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  # What a host's audited action is to the engine: a transaction that already holds the lock.
  defp audited(fun) do
    TestRepo.transaction(fn ->
      Audited.lock!()
      fun.()
    end)
  end

  defp advance(args) do
    AdvanceWorker.perform(%Oban.Job{id: 1, args: args, attempt: 1, max_attempts: 10})
  end

  defp review_xml, do: File.read!("test/fixtures/access_request.bpmn")
  defp start_review!, do: review_xml() |> publish!() |> start!()

  defp parked_at_service! do
    definition = publish!(File.read!("test/fixtures/linear.bpmn"))
    Invoker.set_result({:error, "down"})
    assert_raise RuntimeError, fn -> start!(definition) end

    [instance] = Instance |> Ash.Query.filter(definition_id == ^definition.id) |> Ash.read!()

    [token] =
      Token |> Ash.Query.filter(instance_id == ^instance.id and status == :active) |> Ash.read!()

    {instance, token}
  end

  # Claimed long ago, as the sweep finds a worker that is slow or gone.
  defp make_stale!(token) do
    at = DateTime.add(DateTime.utc_now(), -(AshBpmn.Config.claim_timeout() + 60), :second)

    TestRepo.query!("UPDATE bpmn_tokens SET updated_at = $1 WHERE id = $2", [
      at,
      Ecto.UUID.dump!(token.id)
    ])
  end

  defp lock_row!(table, id) do
    TestRepo.query!("SELECT 1 FROM #{table} WHERE id = $1 FOR UPDATE", [Ecto.UUID.dump!(id)])
  end

  defp key, do: "lo_#{System.unique_integer([:positive])}"

  defp draft!(xml, key), do: Definition.create!(%{key: key, name: key, xml: xml})
  defp publish!(xml, key \\ key()), do: xml |> draft!(key) |> Definition.publish!()

  defp subject! do
    {:ok, subject} =
      Subject.create!(%{
        name: "lock order",
        amount: 0,
        is_privileged: false,
        created_by_id: Ash.UUID.generate()
      })

    subject
  end

  defp start(definition, subject) do
    AshBpmn.start_instance(@domain,
      execution_context: :live,
      definition: definition,
      subject: subject
    )
  end

  defp start!(definition) do
    case start(definition, subject!()) do
      {:ok, instance} -> instance
      {:error, error} -> raise error
    end
  end

  defp tasks_of(instance) do
    HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()
  end

  defp candidate!(task), do: AshBpmn.DataCase.candidate_actor(task)
  defp reload(record), do: Ash.get!(record.__struct__, record.id)

  defp tenant_opts, do: Scope.engine(%Scope{tenant: @acme})

  # One subscription that starts a process, and one event that matches it.
  defp start_trigger_fixture! do
    previous = Application.get_env(:ash_bpmn, :event_source)
    Application.put_env(:ash_bpmn, :event_source, TriggerTest.EventSource)
    TriggerTest.EventSource.reset!()

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_bpmn, :event_source, previous),
        else: Application.delete_env(:ash_bpmn, :event_source)
    end)

    TenantTest.Cursor.create!(%{last_sequence: 0}, tenant_opts())

    %{key: "onboarding", name: "Onboarding", xml: File.read!("test/fixtures/linear.bpmn")}
    |> TenantTest.Definition.create!(tenant_opts())
    |> TenantTest.Definition.publish!(tenant_opts())

    %{key: "rule", match_resource: "TriggerTest.Payout", process_key: "onboarding"}
    |> TenantTest.Subscription.create!(tenant_opts())
    |> TenantTest.Subscription.publish!(tenant_opts())

    TriggerTest.EventSource.append!(@acme)
  end
end
