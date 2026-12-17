# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExpiredOutcomeGatewayTest do
  @moduledoc """
  A task's outcome is what the gateway after it reads, also when nobody decided the task and it
  expired: `task.outcome` is `"expired"` there, as it is on the task's own flows.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{Definition, HumanTask, Invoker, ProcessEvent, Resolver, Token}

  setup do
    Invoker.clear_calls()
    TestJobs.clear()
  end

  test "a flow for the expiry is taken, and not the default" do
    instance = expire!(~s(task.outcome = "expired"))

    assert way_out(instance) == "Other"
    assert Ash.reload!(instance).status == :completed
  end

  test "a flow for anything but an approval is taken" do
    assert ~s(task.outcome != "approved") |> expire!() |> way_out() == "Other"
  end

  test "a flow for no outcome is not" do
    assert "task.outcome = null" |> expire!() |> way_out() == "Default"
  end

  test "the default is taken when no flow is for it" do
    assert ~s(task.outcome = "rejected") |> expire!() |> way_out() == "Default"
  end

  test "the gateway's event names the outcome" do
    instance = expire!(~s(task.outcome = "expired"))

    assert [%{data: %{"task" => %{"outcome" => "expired"}}}] =
             ProcessEvent
             |> Ash.Query.filter(
               instance_id == ^instance.id and node_id == "Route" and
                 kind == :gateway_branch_taken
             )
             |> Ash.read!()
  end

  test "a person's answer is read as before" do
    {instance, task} = start!(~s(task.outcome = "expired"))
    approver = %{id: Resolver.role_member("approver")}
    {:ok, _task} = AshBpmn.complete_task(task, outcome: "approved", actor: approver)

    assert way_out(instance) == "Approved"
  end

  defp expire!(condition) do
    {instance, task} = start!(condition)
    TestJobs.fire!("expire", task.id)
    assert Ash.reload!(task).outcome == "expired"
    instance
  end

  # An approval with one flow out, to a gateway: "approved", `condition`, or the default.
  defp start!(condition) do
    key = "expired_outcome_#{System.unique_integer([:positive])}"

    definition =
      %{key: key, name: key, xml: xml(condition)}
      |> Definition.create!()
      |> Definition.publish!()

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        definition: definition,
        subject: %{id: Ash.UUID.generate(), __struct__: AshBpmn.Test.Subject}
      )

    [task] = HumanTask |> Ash.Query.filter(instance_id == ^instance.id) |> Ash.read!()
    {instance, task}
  end

  defp way_out(instance) do
    [token] =
      Token
      |> Ash.Query.filter(
        instance_id == ^instance.id and node_id in ["Approved", "Other", "Default"]
      )
      |> Ash.read!()

    token.node_id
  end

  defp xml(condition) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_expired_outcome"
                       targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="Process_expired_outcome" name="Expired outcome" isExecutable="true">
        <bpmn2:startEvent id="Start"/>
        <bpmn2:userTask id="Approve" name="Approve">
          <bpmn2:extensionElements>
            <ash:taskConfig>
              <ash:candidates><ash:candidate kind="role" of="approver"/></ash:candidates>
              <ash:outcomes>
                <ash:outcome name="approved"/>
                <ash:outcome name="rejected"/>
              </ash:outcomes>
              <ash:timers><ash:timer kind="expire" hours="8"/></ash:timers>
            </ash:taskConfig>
          </bpmn2:extensionElements>
        </bpmn2:userTask>
        <bpmn2:exclusiveGateway id="Route" default="F_default"/>
        <bpmn2:endEvent id="Approved"/>
        <bpmn2:endEvent id="Other"/>
        <bpmn2:endEvent id="Default"/>
        <bpmn2:sequenceFlow id="F1" sourceRef="Start" targetRef="Approve"/>
        <bpmn2:sequenceFlow id="F2" sourceRef="Approve" targetRef="Route"/>
        <bpmn2:sequenceFlow id="F3" sourceRef="Route" targetRef="Approved">
          <bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression" language="feel">task.outcome = "approved"</bpmn2:conditionExpression>
        </bpmn2:sequenceFlow>
        <bpmn2:sequenceFlow id="F4" sourceRef="Route" targetRef="Other">
          <bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression" language="feel">#{condition}</bpmn2:conditionExpression>
        </bpmn2:sequenceFlow>
        <bpmn2:sequenceFlow id="F_default" sourceRef="Route" targetRef="Default"/>
      </bpmn2:process>
    </bpmn2:definitions>
    """
  end
end
