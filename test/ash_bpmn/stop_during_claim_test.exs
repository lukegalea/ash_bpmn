# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.StopDuringClaimTest do
  @moduledoc """
  Stopping a process while a worker is claiming one of its tokens.

  A claim takes no lock but the token's own row, so it can land between the moment a stop reads
  the live tokens and the moment it kills them. On a host whose rows carry an optimistic lock
  (`AshBpmn.Test.Token` has one) the kill was then refused as stale, and with it the cancel.

  On committed rows and separate connections. In each the claim is written and not committed
  when the stop starts, and commits once the stop waits for it.
  """

  use AshBpmn.CommittedCase, async: false

  alias AshBpmn.Runtime.AdvanceWorker
  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{Definition, Instance, Invoker, Token}

  setup do
    Invoker.set_result(:ok)
    TestJobs.clear()
    on_exit(&TestJobs.clear/0)
  end

  test "the instance is cancelled" do
    instance = instance!("linear.bpmn")
    token = token!(instance, "Service_1")

    assert [{:ok, %{status: :cancelled}}] =
             in_turn(fn -> Token.claim!(token) end, [fn -> AshBpmn.cancel_instance(instance) end])

    assert %{status: :dead, attempts: 1} = Ash.reload!(token)
  end

  test "the instance is cancelled with the one that started it" do
    parent = instance!("linear.bpmn")
    child = instance!("linear.bpmn", %{parent_instance_id: parent.id})
    token = token!(child, "Service_1")

    assert [{:ok, %{status: :cancelled}}] =
             in_turn(fn -> Token.claim!(token) end, [fn -> AshBpmn.cancel_instance(parent) end])

    assert {:cancelled, :dead} = {Ash.reload!(child).status, Ash.reload!(token).status}
  end

  test "the instance is restarted" do
    instance = instance!("linear.bpmn")
    token = token!(instance, "Service_1")

    assert [{:ok, %{superseded: %{status: :superseded}}}] =
             in_turn(fn -> Token.claim!(token) end, [
               fn -> AshBpmn.restart_instance(instance) end
             ])

    assert Ash.reload!(token).status == :dead
  end

  test "a branch reaches an end that stops the others" do
    instance = instance!("terminate.bpmn")
    token = token!(instance, "SlowApproval")
    ending = token!(instance, "End_terminated")

    args = %{
      "instance_id" => instance.id,
      "token_id" => ending.id,
      "node_id" => ending.node_id
    }

    assert [{:ok, :advanced}] =
             in_turn(fn -> Token.claim!(token) end, [
               fn ->
                 AdvanceWorker.perform(%Oban.Job{attempt: 1, max_attempts: 10, args: args})
               end
             ])

    assert {:completed, :dead} = {Ash.reload!(instance).status, Ash.reload!(token).status}
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp definition!(fixture) do
    key = "stop_#{System.unique_integer([:positive])}"
    xml = File.read!("test/fixtures/#{fixture}")
    %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()
  end

  defp instance!(fixture, attrs \\ %{}) do
    Instance.create!(
      Map.merge(
        %{
          definition_id: definition!(fixture).id,
          subject_type: to_string(AshBpmn.Test.Subject),
          subject_id: Ash.UUID.generate(),
          execution_context: :live
        },
        attrs
      )
    )
  end

  defp token!(instance, node_id),
    do: Token.create!(%{instance_id: instance.id, node_id: node_id, status: :active})
end
