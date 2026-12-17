# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.JoinDiagram do
  @moduledoc """
  Small diagrams of a fork and a join, written as nodes and flows, for what a token carries
  past the join.

  A `{:set, id, value}` node is a decision that promotes `value` as `routing.tier`; the value
  may be a function, asked each time the node runs. Everything else is named by its type.
  """

  alias AshBpmn.Test.{DecisionResolver, Definition, HumanTask, Resolver, Subject}

  require Ash.Query

  @doc "Publishes the diagram and starts an instance of it."
  def start!(nodes, flows, opts \\ []) do
    for {:set, id, value} <- nodes do
      DecisionResolver.register(id, fn _inputs ->
        %{outputs: %{"tier" => if(is_function(value), do: value.(), else: value)}}
      end)
    end

    key = "join_#{System.unique_integer([:positive])}"
    definition = Definition.create!(%{key: key, name: key, xml: xml(nodes, flows)})
    if is_nil(definition.graph), do: raise("compile failed: #{inspect(definition.errors)}")

    {:ok, subject} =
      Subject.create!(%{
        name: key,
        amount: 0,
        is_privileged: false,
        property_ids: Keyword.get(opts, :elements, [])
      })

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        definition: Definition.publish!(definition),
        subject: subject
      )

    instance
  end

  @doc "The open tasks of `instance` at `node_id`."
  def open_tasks(instance, node_id) do
    HumanTask
    |> Ash.Query.filter(instance_id == ^instance.id and node_id == ^node_id and status == :open)
    |> Ash.read!()
  end

  @doc "Completes one open task of `instance` at `node_id`."
  def complete!(instance, node_id) do
    [task | _] = open_tasks(instance, node_id)
    approver = %{id: Resolver.role_member("approver")}
    {:ok, _task} = AshBpmn.complete_task(task, outcome: :approved, actor: approver)
  end

  defp xml(nodes, flows) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_join"
                       targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="Process_join" name="Join" isExecutable="true">
        <bpmn2:startEvent id="Start"/>
        #{Enum.map_join(nodes, "\n", &element/1)}
        #{Enum.map_join(flows, "\n", &sequence_flow/1)}
      </bpmn2:process>
    </bpmn2:definitions>
    """
  end

  defp element({:set, id, _value}) do
    """
    <bpmn2:businessRuleTask id="#{id}" name="#{id}">
      <bpmn2:extensionElements>
        <ash:decision ref="#{id}" binding="latest"/>
        <ash:promote><ash:signal name="tier"/></ash:promote>
      </bpmn2:extensionElements>
    </bpmn2:businessRuleTask>
    """
  end

  defp element({:gateway, id}), do: ~s(<bpmn2:parallelGateway id="#{id}"/>)

  defp element({:choice, id, default}),
    do: ~s(<bpmn2:exclusiveGateway id="#{id}" default="#{id}_#{default}"/>)

  defp element({:end, id}), do: ~s(<bpmn2:endEvent id="#{id}"/>)

  defp element({:service, id}) do
    """
    <bpmn2:serviceTask id="#{id}" name="#{id}">
      <bpmn2:extensionElements><ash:taskConfig action="#{id}"/></bpmn2:extensionElements>
    </bpmn2:serviceTask>
    """
  end

  defp element({:task, id}), do: user_task(id, "")

  defp element({:task_for_each, id, as}) do
    user_task(id, """
    <bpmn2:multiInstanceLoopCharacteristics isSequential="false">
      <ash:collection from="subject.property_ids" as="#{as}"/>
    </bpmn2:multiInstanceLoopCharacteristics>
    """)
  end

  defp user_task(id, loop) do
    """
    <bpmn2:userTask id="#{id}" name="#{id}">
      <bpmn2:extensionElements>
        <ash:taskConfig>
          <ash:candidates><ash:candidate kind="role" of="approver"/></ash:candidates>
          <ash:outcomes><ash:outcome name="approved"/></ash:outcomes>
        </ash:taskConfig>
      </bpmn2:extensionElements>
      #{loop}
    </bpmn2:userTask>
    """
  end

  defp sequence_flow({from, to}),
    do: ~s(<bpmn2:sequenceFlow id="#{from}_#{to}" sourceRef="#{from}" targetRef="#{to}"/>)

  defp sequence_flow({from, to, condition}) do
    """
    <bpmn2:sequenceFlow id="#{from}_#{to}" sourceRef="#{from}" targetRef="#{to}">
      <bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression" language="feel">#{condition}</bpmn2:conditionExpression>
    </bpmn2:sequenceFlow>
    """
  end
end
