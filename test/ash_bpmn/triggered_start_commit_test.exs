# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.TriggeredStartCommitTest do
  @moduledoc """
  A process a trigger starts takes its first step once the start has committed, in inline
  mode as in production.

  The sweep starts an instance and writes the dispatch row that says why, in one
  transaction per event; a re-drive does the same in its action's transaction. Production
  Oban runs the instance's first advance after that transaction commits, so the step can
  read the dispatch that started it (a host deciding the step's authority from the
  subscription does). Inline mode used to run it when the start's own step committed, inside
  the event's transaction and before the dispatch row was written: the step found no
  dispatch, and the start was recorded as failed.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.DomainResolver
  alias AshBpmn.Runtime.Step
  alias AshBpmn.Scope
  alias AshBpmn.TenantTest.{Cursor, Definition, Dispatch, Instance, Redrive, Subscription}
  alias AshBpmn.Test.Invoker
  alias AshBpmn.Triggers.Correlator

  @acme Ecto.UUID.generate()

  setup do
    previous_source = Application.get_env(:ash_bpmn, :event_source)
    previous_resolver = Application.get_env(:ash_bpmn, :decision_resolver)

    Application.put_env(:ash_bpmn, :event_source, TriggerTest.EventSource)
    Application.put_env(:ash_bpmn, :decision_resolver, TriggerTest.DecisionResolver)
    TriggerTest.DecisionResolver.set_exists?(true)
    TriggerTest.DecisionResolver.set_decide(:default)
    TriggerTest.EventSource.reset!()
    TriggerTest.RedriveAuthority.reset!()
    Cursor.create!(%{last_sequence: 0}, engine_scope(@acme))

    on_exit(fn ->
      Invoker.set_result(:ok)
      TriggerTest.RedriveAuthority.reset!()
      restore_env(:event_source, previous_source)
      restore_env(:decision_resolver, previous_resolver)
    end)

    :ok
  end

  describe "a sweep" do
    test "the first step reads the committed dispatch that started its instance" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      watch_first_step!()

      event = TriggerTest.EventSource.append!(@acme)
      assert :ok = sweep!()

      assert [%{status: :started, instance_id: instance_id, event_id: event_id}] =
               dispatches(sub.id)

      assert event_id == event.id
      assert_received {:first_step, [%{status: :started, instance_id: ^instance_id}]}
      assert instance!(instance_id).status == :completed
    end

    test "a first step that fails leaves the start recorded as started, and reports the failure" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      Invoker.set_result({:error, :host_refused})
      TriggerTest.EventSource.append!(@acme)

      # Production runs the advance as a job of its own, after the sweep's transaction: its
      # failure is that job's, and the start stays recorded. Inline mode reports it to
      # whoever ran the chain, here the sweep, once the start has committed.
      assert_raise RuntimeError, ~r/host_refused/, fn -> sweep!() end

      assert [%{status: :started, instance_id: instance_id}] = dispatches(sub.id)
      assert instance!(instance_id).status != :completed
    end

    test "a replayed sweep does not run the first step again" do
      publish_definition!("onboarding")
      _sub = subscribe!("rule")
      watch_first_step!()
      TriggerTest.EventSource.append!(@acme)

      assert :ok = sweep!()
      assert_received {:first_step, _}
      assert :ok = sweep!()
      refute_received {:first_step, _}
    end
  end

  describe "a boundary the engine does not own" do
    test "nothing a step deferred runs when the transaction rolls back" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      watch_first_step!()
      event = TriggerTest.EventSource.append!(@acme)
      repo = AshBpmn.TestRepo

      assert {:error, :abandoned} =
               Step.boundary(fn ->
                 repo.transaction(fn ->
                   Correlator.dispatch_event(event, [sub], ctx())
                   repo.rollback(:abandoned)
                 end)
               end)

      refute_received {:first_step, _}
      assert dispatches(sub.id) == []
      assert instances() == []
    end

    test "nothing a step deferred runs when the transaction raises" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      watch_first_step!()
      event = TriggerTest.EventSource.append!(@acme)
      repo = AshBpmn.TestRepo

      assert_raise RuntimeError, "after the start", fn ->
        Step.boundary(fn ->
          repo.transaction(fn ->
            Correlator.dispatch_event(event, [sub], ctx())
            raise "after the start"
          end)
        end)
      end

      refute_received {:first_step, _}
      refute Step.in_step?()

      # The next boundary starts clean: nothing left over from the one that raised.
      assert {:ok, :ok} = Step.boundary(fn -> {:ok, :ok} end)
      refute_received {:first_step, _}
    end

    test "an inner boundary waits for the outermost one" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      test_pid = self()

      Invoker.set_result(fn ->
        send(test_pid, {:first_step, Process.get(:outer_done?, false)})
        :ok
      end)

      event = TriggerTest.EventSource.append!(@acme)
      repo = AshBpmn.TestRepo

      assert {:ok, :ok} =
               Step.boundary(fn ->
                 result =
                   Step.boundary(fn ->
                     repo.transaction(fn -> Correlator.dispatch_event(event, [sub], ctx()) end)
                   end)

                 refute_received {:first_step, _}
                 Process.put(:outer_done?, true)
                 result
               end)

      assert_received {:first_step, true}
      Process.delete(:outer_done?)
    end

    test "a result that is not {:ok, _} drops what was deferred" do
      publish_definition!("onboarding")
      sub = subscribe!("rule")
      watch_first_step!()
      event = TriggerTest.EventSource.append!(@acme)
      repo = AshBpmn.TestRepo

      assert :committed_but_unsaid =
               Step.boundary(fn ->
                 {:ok, :ok} =
                   repo.transaction(fn -> Correlator.dispatch_event(event, [sub], ctx()) end)

                 :committed_but_unsaid
               end)

      refute_received {:first_step, _}
    end
  end

  describe "a re-drive" do
    test "the first step reads the committed dispatch the re-drive wrote" do
      sub = subscribe!("rule")
      event = TriggerTest.EventSource.append!(@acme)
      :ok = sweep!()
      assert [%{status: :failed, reason: :no_definition}] = dispatches(sub.id)

      publish_definition!("onboarding")
      watch_first_step!()

      assert {:ok, [%{outcome: :started, dispatch_id: dispatch_id}]} =
               Redrive.redrive_failed(
                 %{from_sequence: event.sequence, to_sequence: event.sequence},
                 actor: %{id: Ecto.UUID.generate(), operator?: true},
                 tenant: @acme
               )

      assert_received {:first_step, rows}
      assert Enum.any?(rows, &(&1.id == dispatch_id and &1.status == :started))
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

  # The first step's service task reads the tenant's dispatches as it runs and sends them
  # here, so the test sees what that step could see.
  defp watch_first_step! do
    test_pid = self()

    Invoker.set_result(fn ->
      send(test_pid, {:first_step, all_dispatches()})
      :ok
    end)
  end

  defp ctx do
    domain = AshBpmn.TenantTest.Domain

    %{
      scope: %Scope{tenant: @acme, actor: AshBpmn.SystemActor.sweep(), domain: domain},
      tenant: @acme,
      domain: domain,
      resources: DomainResolver.resolve!("Elixir.AshBpmn.TenantTest.Domain"),
      event_source: TriggerTest.EventSource
    }
  end

  defp engine_scope(tenant), do: Scope.engine(%Scope{tenant: tenant})

  defp sweep!, do: AshBpmn.Triggers.SweepWorker.perform(%Oban.Job{args: %{"tenant" => @acme}})

  defp publish_definition!(key) do
    xml = File.read!("test/fixtures/linear.bpmn")
    defn = Definition.create!(%{key: key, name: "Test #{key}", xml: xml}, engine_scope(@acme))

    AshBpmn.TestRepo.query!(
      "UPDATE tenant_bpmn_definitions SET status = 'published' WHERE id = '#{defn.id}'"
    )

    defn
  end

  defp subscribe!(key) do
    %{key: key, match_resource: "TriggerTest.Payout", process_key: "onboarding"}
    |> Subscription.create!(engine_scope(@acme))
    |> Subscription.publish!(engine_scope(@acme))
  end

  defp dispatches(subscription_id) do
    Dispatch
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(subscription_id == ^subscription_id)
    |> Ash.read!(engine_scope(@acme))
  end

  defp all_dispatches, do: Ash.read!(Dispatch, engine_scope(@acme))

  defp instances, do: Ash.read!(Instance, engine_scope(@acme))

  defp instance!(id) do
    Instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(engine_scope(@acme))
  end

  defp restore_env(key, nil), do: Application.delete_env(:ash_bpmn, key)
  defp restore_env(key, value), do: Application.put_env(:ash_bpmn, key, value)
end
