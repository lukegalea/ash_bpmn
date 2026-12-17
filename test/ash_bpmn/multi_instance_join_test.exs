# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.MultiInstanceJoinTest do
  @moduledoc """
  A multi-instance activity that waits, for a person or for a child process: what follows it
  runs once, after the last element, as it does after a service task.
  """

  use AshBpmn.DataCase, async: false

  import AshBpmn.Test.MultiInstanceSupport

  alias AshBpmn.Runtime.{DomainResolver, Reenqueue}
  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Scope
  alias AshBpmn.Test.{Definition, Invoker, Token}

  setup do
    Invoker.clear_calls()
    Invoker.set_result(:ok)
    TestJobs.clear()
  end

  describe "a task for each element" do
    test "what follows runs once, after the last" do
      instance = start_approvals!(["p1", "p2", "p3"])
      [first, second, third] = tasks(instance)

      complete!(first, "approved")
      complete!(second, "approved")
      assert invoked() == []
      assert status(instance) == :running

      complete!(third, "approved")
      assert invoked() == ["grant"]
      assert status(instance) == :completed

      assert [2, 1] =
               instance
               |> events(:branch_completed)
               |> Enum.map(& &1.data["instances_remaining"])
               |> Enum.reject(&is_nil/1)
               |> Enum.sort(:desc)
    end

    test "the element does not travel on" do
      instance = start_approvals!(["p1", "p2"])
      for task <- tasks(instance), do: complete!(task, "approved")

      assert [%{routing: routing}] = tokens(instance, "Approved")
      refute Map.has_key?(routing, "property_id")
    end

    test "elements that ended differently have no outcome in common, whoever was last" do
      for outcomes <- [["approved", "rejected"], ["rejected", "approved"]] do
        Invoker.clear_calls()
        instance = start_approvals!(["p1", "p2"])
        for {task, outcome} <- Enum.zip(tasks(instance), outcomes), do: complete!(task, outcome)

        assert invoked() == ["refuse"]
        assert status(instance) == :completed
      end
    end

    test "one element is the single case" do
      instance = start_approvals!(["p1"])
      [task] = tasks(instance)
      complete!(task, "approved")
      assert invoked() == ["grant"]
    end
  end

  describe "a lost or failed step after the activity" do
    setup do
      previous = Application.get_env(:ash_bpmn, :oban_testing)
      Application.put_env(:ash_bpmn, :oban_testing, nil)
      start_supervised!({Oban, repo: AshBpmn.TestRepo, testing: :manual})
      on_exit(fn -> Application.put_env(:ash_bpmn, :oban_testing, previous) end)
    end

    # The token past the activity names no parent, so its first job is what says.
    test "is given another job with the outcome the elements share" do
      for {outcomes, expected} <- [
            {["approved", "approved"], "approved"},
            {["approved", "rejected"], nil}
          ] do
        instance = start_approvals!(["p1", "p2"])
        Oban.drain_queue(queue: AshBpmn.Config.queue(), with_recursion: true)
        for {task, outcome} <- Enum.zip(tasks(instance), outcomes), do: complete!(task, outcome)

        assert [%{status: :active} = token] = tokens(instance, "Approved")
        resources = DomainResolver.resolve!()

        assert {:ok, ^expected} =
                 Reenqueue.outcome(resources, token, instance, Scope.system(:sweep))
      end
    end
  end

  describe "a task for each element, with flows of its own" do
    test "no flow for the outcome they share refuses the last completion" do
      instance = start_approvals!(["p1", "p2"], &own_flow/1)
      [first, second] = tasks(instance)

      complete!(first, "rejected")
      assert {:error, %{message: message}} = complete(second, "rejected")
      assert message =~ "no outgoing flow selected from Approve"
      assert Ash.reload!(second).status == :open
    end

    test "elements that ended differently with no flow for it fail the instance, saying so" do
      instance = start_approvals!(["p1", "p2"], &own_flow/1)
      [first, second] = tasks(instance)

      complete!(first, "approved")
      assert %{status: :completed, outcome: "rejected"} = complete!(second, "rejected")

      assert status(instance) == :failed
      assert [%{data: data}] = events(instance, :action_failed)
      assert data["reason"] == "no_flow_selected"
      assert data["error"] =~ "its elements ended differently: approved, rejected"
    end

    defp own_flow(xml) do
      String.replace(
        xml,
        ~s(<bpmn2:sequenceFlow id="Flow_2" sourceRef="Approve" targetRef="Approved"/>),
        ~s(<bpmn2:sequenceFlow id="Flow_2" sourceRef="Approve" targetRef="Approved">) <>
          ~s(<bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression" language="feel">) <>
          ~s(task.outcome = "approved"</bpmn2:conditionExpression></bpmn2:sequenceFlow>)
      )
    end
  end

  describe "expiry" do
    test "an element that expires is done, and the rest go on waiting" do
      instance = start_approvals!(["p1", "p2"])
      [first, second] = tasks(instance)

      TestJobs.fire!("expire", first.id)
      assert Ash.reload!(second).status == :open
      assert invoked() == []

      complete!(second, "approved")
      assert invoked() == ["refuse"]
      assert status(instance) == :completed
    end

    test "the last element to expire carries on once" do
      instance = start_approvals!(["p1", "p2"])
      for task <- tasks(instance), do: TestJobs.fire!("expire", task.id)

      assert [_] = tokens(instance, "Approved")
      assert invoked() == ["refuse"]
      assert status(instance) == :completed
    end

    test "elements that all expired read \"expired\" at the gateway after them" do
      instance = start_approvals!(["p1", "p2"], &on_expired/1)
      for task <- tasks(instance), do: TestJobs.fire!("expire", task.id)

      assert invoked() == ["grant"]
      assert status(instance) == :completed
    end

    test "an element that expired and one that was answered have no outcome in common" do
      for expire_first? <- [true, false] do
        Invoker.clear_calls()
        instance = start_approvals!(["p1", "p2"], &on_expired/1)
        [first, second] = tasks(instance)

        if expire_first? do
          TestJobs.fire!("expire", first.id)
          complete!(second, "approved")
        else
          complete!(first, "approved")
          TestJobs.fire!("expire", second.id)
        end

        assert invoked() == ["refuse"]
        assert status(instance) == :completed
      end
    end

    defp on_expired(xml) do
      String.replace(
        xml,
        ~s(task.outcome = "approved"</bpmn2:conditionExpression>),
        ~s(task.outcome = "expired"</bpmn2:conditionExpression>)
      )
    end
  end

  test "a cancel with some elements done ends the rest, and nothing follows" do
    instance = start_approvals!(["p1", "p2", "p3"])
    [first | rest] = tasks(instance)
    complete!(first, "approved")

    assert {:ok, %{status: :cancelled}} = AshBpmn.cancel_instance(instance)

    assert Enum.map(rest, &Ash.reload!(&1).status) == [:cancelled, :cancelled]
    assert [] = tokens(instance, "Approved")
    assert Enum.all?(elements(instance, "Approve"), &(&1.status in [:consumed, :dead]))
  end

  describe "a child process for each element" do
    test "the parent goes on once, after the last" do
      instance = start_calls!(["p1", "p2", "p3"], "child_review.bpmn")
      [first, second, third] = children(instance)

      finish!(first)
      finish!(second)
      refute "after_child" in invoked()
      assert status(instance) == :running

      finish!(third)
      assert Enum.count(invoked(), &(&1 == "after_child")) == 1
      assert status(instance) == :completed
      assert [%{routing: routing}] = tokens(instance, "AfterChild")
      refute Map.has_key?(routing, "property_id")
    end

    test "children that end at once are counted the same way" do
      instance = start_calls!(["p1", "p2", "p3"], "linear.bpmn")

      assert length(children(instance)) == 3
      assert Enum.count(invoked(), &(&1 == "after_child")) == 1
      assert status(instance) == :completed
    end

    test "an error no child catches fails the parent, and a retry finishes the activity" do
      instance = start_calls!(["p1", "p2"], "child_review.bpmn")
      [first, second] = children(instance)

      [task] = tasks(first)
      complete!(task, "rejected")
      assert status(instance) == :failed

      # The other child ends meanwhile. The activity is not over: one element is owed.
      finish!(second)
      assert [] = tokens(instance, "AfterChild")

      assert {:ok, _} = AshBpmn.retry_instance(Ash.reload!(instance))
      [again] = children(instance) |> Enum.reject(&(&1.id in [first.id, second.id]))
      finish!(again)

      assert Enum.count(invoked(), &(&1 == "after_child")) == 1
      assert status(instance) == :completed
    end
  end

  describe "a fan-out that was running before its activity joined" do
    test "the elements that had gone on are left alone, and the rest go on once" do
      instance = start_approvals!(["p1", "p2", "p3"])
      [first, second, third] = tasks(instance)
      carried_on_alone!(instance, first)
      assert invoked() == ["grant"]

      complete!(second, "approved")
      assert invoked() == ["grant"]

      complete!(third, "approved")
      assert invoked() == ["grant", "grant"]
      assert status(instance) == :completed
    end

    # What a completion wrote then: the element's own token on past the task.
    defp carried_on_alone!(instance, task) do
      complete!(task, "approved")
      done = Ash.get!(Token, task.token_id)

      token =
        Token.create!(%{
          instance_id: instance.id,
          node_id: "Approved",
          status: :active,
          parent_token_id: done.id,
          routing: done.routing
        })

      AshBpmn.Runtime.Oban.insert(AshBpmn.Runtime.AdvanceWorker, %{
        "instance_id" => instance.id,
        "token_id" => token.id,
        "node_id" => "Approved",
        "task_outcome" => "approved"
      })
    end
  end

  describe "boundary events, which belong to the whole activity" do
    test "a timer on a multi-instance activity is refused" do
      for {fixture, node} <- [
            {"multi_instance_approval.bpmn", "Approve"},
            {"multi_instance_call.bpmn", "Onboard"}
          ],
          interrupting <- ["true", "false"] do
        assert refusal(fixture, """
               <bpmn2:boundaryEvent id="Late" attachedToRef="#{node}" cancelActivity="#{interrupting}">
                 <bpmn2:timerEventDefinition>
                   <bpmn2:timeDuration>PT1H</bpmn2:timeDuration>
                 </bpmn2:timerEventDefinition>
               </bpmn2:boundaryEvent>
               """) =~ "puts a timer on multi-instance activity '#{node}'"
      end
    end

    test "an error is refused" do
      assert refusal("multi_instance_call.bpmn", """
             <bpmn2:boundaryEvent id="Late" attachedToRef="Onboard">
               <bpmn2:errorEventDefinition errorRef="Error_1"/>
             </bpmn2:boundaryEvent>
             """) =~ "catches an error on multi-instance activity 'Onboard'"
    end

    defp refusal(fixture, boundary) do
      xml =
        "test/fixtures/#{fixture}"
        |> File.read!()
        |> String.replace(
          "<bpmn2:process ",
          ~s(<bpmn2:error id="Error_1" errorCode="NO"/><bpmn2:process )
        )
        |> String.replace(
          "</bpmn2:process>",
          boundary <>
            ~s(<bpmn2:endEvent id="End_late"/>) <>
            ~s(<bpmn2:sequenceFlow id="Flow_late" sourceRef="Late" targetRef="End_late"/>) <>
            "</bpmn2:process>"
        )

      definition =
        Definition.create!(%{
          key: "refused_#{System.unique_integer([:positive])}",
          name: "Refused",
          xml: xml
        })

      refute definition.graph
      Enum.map_join(definition.errors, " ", & &1["message"])
    end
  end

  defp finish!(child) do
    [task] = tasks(child)
    complete!(task, "approved")
  end
end
