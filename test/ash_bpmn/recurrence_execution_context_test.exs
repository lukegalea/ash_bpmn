# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.RecurrenceExecutionContextTest do
  @moduledoc """
  A recurring process that supersedes its own open run keeps the execution context's rule:
  only `:live` work has effects.

  The new run is an ordinary start, so its service task is refused or answered from its stub
  exactly as a first run's is. Superseding the earlier run cancels it and fires nothing.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{Definition, HumanTask, Instance, Invoker, ProcessEvent, Subject}

  @recurring """
  <?xml version="1.0" encoding="UTF-8"?>
  <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                     xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                     id="D" targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
    <bpmn2:process id="P" isExecutable="true">
      <bpmn2:extensionElements>
        <ash:recurrence key="subject.created_by_id" mode="supersede"/>
      </bpmn2:extensionElements>
      <bpmn2:startEvent id="Start"><bpmn2:outgoing>F1</bpmn2:outgoing></bpmn2:startEvent>
      <bpmn2:serviceTask id="Charge">
        <bpmn2:extensionElements>
          <ash:taskConfig action="charge_card"/>
          STUB
        </bpmn2:extensionElements>
        <bpmn2:incoming>F1</bpmn2:incoming>
        <bpmn2:outgoing>F2</bpmn2:outgoing>
      </bpmn2:serviceTask>
      <bpmn2:userTask id="Review">
        <bpmn2:extensionElements>
          <ash:taskConfig>
            <ash:candidates>
              <ash:candidate kind="user" of="subject.created_by_id"/>
            </ash:candidates>
            <ash:outcomes><ash:outcome name="approved"/></ash:outcomes>
          </ash:taskConfig>
        </bpmn2:extensionElements>
        <bpmn2:incoming>F2</bpmn2:incoming>
        <bpmn2:outgoing>F3</bpmn2:outgoing>
      </bpmn2:userTask>
      <bpmn2:endEvent id="End"><bpmn2:incoming>F3</bpmn2:incoming></bpmn2:endEvent>
      <bpmn2:sequenceFlow id="F1" sourceRef="Start" targetRef="Charge"/>
      <bpmn2:sequenceFlow id="F2" sourceRef="Charge" targetRef="Review"/>
      <bpmn2:sequenceFlow id="F3" sourceRef="Review" targetRef="End"/>
    </bpmn2:process>
  </bpmn2:definitions>
  """

  @stub """
  <ash:stub>
    <ash:output name="approved" from="true"/>
  </ash:stub>
  """

  setup do
    Invoker.clear_calls()
    TestJobs.clear()
    on_exit(fn -> Invoker.clear_calls() end)
    :ok
  end

  describe "superseded under a context that is not live" do
    for context <- [:scenario, :eval, :shadow] do
      test "#{context}: the new run's task answers from its stub, and nothing is invoked" do
        definition = publish!(String.replace(@recurring, "STUB", @stub))
        owner = Ash.UUID.generate()

        first = start!(definition, owner, execution_context: unquote(context))
        second = start!(definition, owner, execution_context: unquote(context))

        assert reload(first).status == :superseded
        assert reload(second).status == :running
        assert reload(second).execution_context == unquote(context)

        assert Invoker.recorded_calls() == []
        assert events(first, :action_invoked) == []
        assert events(second, :action_invoked) == []

        # Each run answered from the stub; the supersede itself ran nothing.
        assert [%{data: %{"execution_context" => context_name}}] =
                 events(second, :action_simulated)

        assert context_name == to_string(unquote(context))
        assert [%{status: :cancelled}] = tasks_of(first)
        assert [%{status: :open}] = tasks_of(second)
      end

      test "#{context}: with no stub the new run is refused, and nothing new is invoked" do
        definition = publish!(String.replace(@recurring, "STUB", ""))
        owner = Ash.UUID.generate()

        # The earlier run is live, so it is still open at its review when the new run starts.
        first = start!(definition, owner, execution_context: :live)
        assert [{_, "charge_card", _}] = Invoker.recorded_ctxs()

        second = start!(definition, owner, execution_context: unquote(context))

        assert reload(second).status == :failed
        assert [{_, "charge_card", _}] = Invoker.recorded_ctxs()
        assert events(second, :action_invoked) == []
        assert [%{data: %{"reason" => "not_live"}}] = events(second, :effect_refused)

        # A run that is not live never ends a live run's open work.
        assert reload(first).status == :running
        assert [%{status: :open}] = tasks_of(first)
      end
    end

    test "a run started without a context is refused, stub or not, and supersedes as usual" do
      definition = publish!(String.replace(@recurring, "STUB", @stub))
      owner = Ash.UUID.generate()

      first = start!(definition, owner, [])
      second = start!(definition, owner, [])

      assert reload(second).status == :failed
      assert Invoker.recorded_calls() == []
      assert events(first, :action_simulated) == []
      assert events(second, :action_simulated) == []
      assert [%{data: %{"reason" => "missing"}}] = events(second, :effect_refused)
    end
  end

  describe "supersession stays within one execution context" do
    test "a live run and a shadow run for the same key leave each other alone" do
      definition = publish!(String.replace(@recurring, "STUB", @stub))
      owner = Ash.UUID.generate()

      live = start!(definition, owner, execution_context: :live)
      shadow = start!(definition, owner, execution_context: :shadow)
      assert reload(live).status == :running
      assert reload(shadow).status == :running

      # A later shadow run replaces the earlier shadow run, and only that one.
      shadow_again = start!(definition, owner, execution_context: :shadow)
      assert reload(shadow).status == :superseded
      assert reload(shadow_again).status == :running
      assert reload(live).status == :running
      assert [%{status: :open}] = tasks_of(live)
    end
  end

  describe ":live" do
    test "a recurring run supersedes the earlier run and invokes its own task once" do
      definition = publish!(String.replace(@recurring, "STUB", @stub))
      owner = Ash.UUID.generate()

      first = start!(definition, owner, execution_context: :live)
      second = start!(definition, owner, execution_context: :live)

      assert reload(first).status == :superseded
      assert reload(second).status == :running

      # One invocation per run's own start: the supersede fires nothing of its own.
      assert [{_, "charge_card", _}, {_, "charge_card", _}] = Invoker.recorded_ctxs()
      assert events(second, :action_simulated) == []
    end
  end

  defp publish!(xml) do
    key = "rec_ec_#{System.unique_integer([:positive])}"
    defn = Definition.create!(%{key: key, name: "rec", xml: xml})
    if is_nil(defn.graph), do: raise("compile failed: #{inspect(defn.errors)}")
    Definition.publish!(defn)
  end

  defp start!(definition, owner, opts) do
    {:ok, subject} =
      Subject.create!(%{name: "rec", amount: 0, is_privileged: false, created_by_id: owner})

    {:ok, instance} =
      AshBpmn.start_instance(
        AshBpmn.Test.Domain,
        [definition: definition, subject: subject] ++ opts
      )

    instance
  end

  defp read(resource, filter) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(^filter)
    |> Ash.read!(authorize?: false)
  end

  defp reload(instance), do: hd(read(Instance, id: instance.id))
  defp tasks_of(instance), do: read(HumanTask, instance_id: instance.id)
  defp events(instance, kind), do: read(ProcessEvent, instance_id: instance.id, kind: kind)
end
