# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.MultiInstanceRaceTest do
  @moduledoc """
  The last two elements of a multi-instance activity finishing at the same moment, on committed
  rows and separate connections. Each must see the other: were both to find the other still
  standing, neither would carry the activity on and the process would wait for nobody.

  Every row of the fan-out is held until both wait, so neither has read the other's end.
  """

  use AshBpmn.CommittedCase, async: false

  import AshBpmn.Test.MultiInstanceSupport

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.Invoker

  setup do
    Invoker.clear_calls()
    Invoker.set_result(:ok)
    TestJobs.clear()
    on_exit(&TestJobs.clear/0)
  end

  test "two people complete the last two tasks" do
    instance = start_approvals!(["p1", "p2"])
    [first, second] = tasks(instance)

    assert [{:ok, _}, {:ok, _}] =
             in_turn(fn -> hold!(instance) end, [
               fn -> complete(first, "approved") end,
               fn -> complete(second, "approved") end
             ])

    assert invoked() == ["grant"]
    assert status(instance) == :completed
  end

  test "the last two child processes end" do
    instance = start_calls!(["p1", "p2"], "child_review.bpmn")
    [[first], [second]] = instance |> children() |> Enum.map(&tasks/1)

    assert [{:ok, _}, {:ok, _}] =
             in_turn(fn -> hold!(instance) end, [
               fn -> complete(first, "approved") end,
               fn -> complete(second, "approved") end
             ])

    assert invoked() == ["after_child"]
    assert status(instance) == :completed
  end

  # A step of the parent for one element holds the parent and then asks for that element's
  # token. A child that fails the parent meanwhile waits for the parent, so what it holds by
  # then must not be that token.
  test "a child process that fails the parent does not hold the other elements" do
    instance = start_calls!(["p1", "p2"], "child_review.bpmn")
    [failing, other] = children(instance)
    [task] = tasks(failing)

    {:ok, completion} =
      TestRepo.transaction(fn ->
        lock_row!("bpmn_instances", instance.id, "FOR UPDATE")
        completion = Task.async(fn -> complete(task, "rejected") end)
        await_waiting!(1)
        lock_row!("bpmn_tokens", other.parent_token_id, "FOR UPDATE NOWAIT")
        completion
      end)

    assert {:ok, _} = Task.await(completion, 30_000)
    assert status(instance) == :failed
  end

  test "a child process ends while the parent is cancelled" do
    instance = start_calls!(["p1", "p2"], "child_review.bpmn")
    [[first], [_second]] = instance |> children() |> Enum.map(&tasks/1)

    results =
      in_turn(fn -> hold!(instance) end, [
        fn -> complete(first, "approved") end,
        fn -> AshBpmn.cancel_instance(instance) end
      ])

    refute deadlock?(results)
    assert [{:ok, _}, {:ok, %{status: :cancelled}}] = results
    assert invoked() == []
    assert Enum.sort(Enum.map(children(instance), & &1.status)) == [:cancelled, :completed]
  end

  defp lock_row!(table, id, lock),
    do: TestRepo.query!("SELECT 1 FROM #{table} WHERE id = $1 #{lock}", [Ecto.UUID.dump!(id)])

  defp hold!(instance) do
    TestRepo.query!(
      "SELECT 1 FROM bpmn_tokens WHERE instance_id = $1 ORDER BY id FOR UPDATE",
      [Ecto.UUID.dump!(instance.id)]
    )
  end
end
