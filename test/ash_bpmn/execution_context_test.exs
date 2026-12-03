# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExecutionContextTest do
  @moduledoc """
  Only live work has effects.

  A service or send task, under either binding, reaches its callee only when its instance
  runs in `:live`, and the callee is told so. In `:scenario`, `:eval` or `:shadow` it answers
  from the `ash:stub` its process declares, or it is refused. The refusals come first here,
  because they are the point: a context that is missing, unknown or unreadable is never taken
  for live, and a stub is no licence when the context itself cannot be read.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Interpreter
  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{CallablesRecorder, Definition, Instance, Invoker, ProcessEvent, Subject}

  @stubbed """
  <?xml version="1.0" encoding="UTF-8"?>
  <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                     xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                     id="D" targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
    <bpmn2:process id="P" isExecutable="true">
      <bpmn2:startEvent id="Start"><bpmn2:outgoing>F1</bpmn2:outgoing></bpmn2:startEvent>
      <bpmn2:serviceTask id="Charge">
        <bpmn2:extensionElements>
          BINDING
          <ash:inputs>
            <ash:input name="amount" from="subject.amount"/>
            <ash:input name="tier" from="&quot;standard&quot;"/>
          </ash:inputs>
          <ash:stub>
            <ash:output name="approved" from="subject.amount &lt; 1000"/>
          </ash:stub>
          <ash:promote><ash:signal name="approved"/></ash:promote>
        </bpmn2:extensionElements>
        <bpmn2:incoming>F1</bpmn2:incoming>
        <bpmn2:outgoing>F2</bpmn2:outgoing>
      </bpmn2:serviceTask>
      <bpmn2:endEvent id="End"><bpmn2:incoming>F2</bpmn2:incoming></bpmn2:endEvent>
      <bpmn2:sequenceFlow id="F1" sourceRef="Start" targetRef="Charge"/>
      <bpmn2:sequenceFlow id="F2" sourceRef="Charge" targetRef="End"/>
    </bpmn2:process>
  </bpmn2:definitions>
  """

  @invoker_binding ~s(<ash:taskConfig action="charge_card"/>)
  @call_binding ~s(<ash:call ref="AshBpmn.Test.RuntimeCallablesDomain.record_inputs"/>)

  setup do
    Invoker.clear_calls()
    CallablesRecorder.clear()
    TestJobs.clear()
    on_exit(fn -> Invoker.clear_calls() end)
    :ok
  end

  describe "a missing context is refused, never assumed live" do
    test "an instance started without one fails at its service task, and nothing is invoked" do
      instance = start!(File.read!("test/fixtures/linear.bpmn"), [])

      assert Invoker.recorded_calls() == []
      assert reload(instance).execution_context == nil
      assert reload(instance).status == :failed

      assert %{"reason" => "missing", "action" => "do_something", "execution_context" => nil} =
               refusal(instance).data

      failed = event!(instance, :action_failed)
      assert failed.node_id == "Service_1"
      assert failed.data["reason"] == "effect_refused"
      assert failed.data["error"] =~ "never assumed live"
    end

    test "the refusal is an answer, not a fault: the token is not handed back for a retry" do
      instance = start!(File.read!("test/fixtures/linear.bpmn"), [])

      assert [token] = tokens(instance)
      assert token.status != :active
      assert token.attempts == 1
    end

    test "an ash:call task is refused the same way, and its callable never runs" do
      instance = start!(String.replace(@stubbed, "BINDING", @call_binding), [])

      assert CallablesRecorder.recorded() == []
      assert reload(instance).status == :failed

      assert %{"reason" => "missing", "action" => "AshBpmn.Test.RuntimeCallablesDomain." <> _} =
               refusal(instance).data
    end

    test "a declared stub does not stand in when the context is missing" do
      instance = start!(String.replace(@stubbed, "BINDING", @invoker_binding), [])

      assert refusal(instance).data["reason"] == "missing"
      assert events(instance, :action_simulated) == []
    end
  end

  describe "an unknown context is refused" do
    test "at the start, so no instance records it" do
      key = key()

      assert {:error, _} =
               start(File.read!("test/fixtures/linear.bpmn"),
                 execution_context: :sandbox,
                 key: key
               )

      assert [] ==
               Instance
               |> Ash.Query.filter(definition.key == ^key)
               |> Ash.read!(authorize?: false)

      assert Invoker.recorded_calls() == []
    end

    test "at the service task, when the stored value is not one of the four" do
      # A value that reached the column some other way than the action: the column is text,
      # and the constraint lives in the resource, not in Postgres.
      assert {:error, {:incident, :effect_refused, message, data}} =
               dispatch_service_task(%{id: Ash.UUID.generate(), execution_context: "sandbox"})

      assert data["reason"] == "unknown"
      assert message =~ "not one of :live, :scenario, :eval or :shadow"
      assert Invoker.recorded_calls() == []
    end
  end

  describe "an unreadable (errored) context is refused" do
    for {label, instance} <- [
          {"a field the reader may not see",
           quote(do: %Ash.ForbiddenField{field: :execution_context})},
          {"a field that was not loaded", quote(do: %Ash.NotLoaded{field: :execution_context})}
        ] do
      test "#{label}" do
        instance = %{id: Ash.UUID.generate(), execution_context: unquote(instance)}

        assert {:error, {:incident, :effect_refused, _message, %{"reason" => "unreadable"}}} =
                 dispatch_service_task(instance)

        assert Invoker.recorded_calls() == []
      end
    end

    test "no instance at all" do
      assert {:error, {:incident, :effect_refused, _message, %{"reason" => "unreadable"}}} =
               dispatch_service_task(nil)

      assert Invoker.recorded_calls() == []
    end

    test "an instance struct with no context field" do
      assert {:error, {:incident, :effect_refused, _message, %{"reason" => "unreadable"}}} =
               dispatch_service_task(%{id: Ash.UUID.generate()})
    end
  end

  describe "outside :live, with no stub" do
    for context <- [:scenario, :eval, :shadow] do
      test "#{context} is refused, and the invoker is never called" do
        instance =
          start!(File.read!("test/fixtures/linear.bpmn"), execution_context: unquote(context))

        assert Invoker.recorded_calls() == []
        assert reload(instance).status == :failed

        assert %{"reason" => "not_live", "execution_context" => unquote(to_string(context))} =
                 refusal(instance).data
      end
    end
  end

  describe "outside :live, with a stub" do
    test "the task answers from its stub, promoted like a result, and nothing is invoked" do
      instance =
        start!(String.replace(@stubbed, "BINDING", @invoker_binding),
          execution_context: :scenario,
          amount: 250
        )

      assert Invoker.recorded_calls() == []
      assert reload(instance).status == :completed
      assert events(instance, :action_invoked) == []

      simulated = event!(instance, :action_simulated)
      assert simulated.node_id == "Charge"
      assert simulated.data["action"] == "charge_card"
      assert simulated.data["execution_context"] == "scenario"
      # Recorded exactly as an invocation's are: inputs bounded for the log, the promoted
      # signal as the token carries it.
      assert simulated.data["inputs"] == %{"amount" => "250", "tier" => "standard"}
      assert simulated.data["promoted"] == %{"approved" => "true"}
    end

    test "an ash:call task answers from its stub, and the callable never runs" do
      instance =
        start!(String.replace(@stubbed, "BINDING", @call_binding),
          execution_context: :eval,
          amount: 5000
        )

      assert CallablesRecorder.recorded() == []
      assert reload(instance).status == :completed
      assert event!(instance, :action_simulated).data["promoted"] == %{"approved" => "false"}
    end
  end

  describe ":live" do
    test "the invoker is called and told the work is live" do
      instance = start!(File.read!("test/fixtures/linear.bpmn"), execution_context: :live)

      assert [{_, "do_something", ctx}] = Invoker.recorded_ctxs()
      assert ctx[:execution_context] == :live
      assert reload(instance).status == :completed
      assert event!(instance, :action_invoked).data["execution_context"] == "live"
    end

    test "a declared stub does not replace live work" do
      instance =
        start!(String.replace(@stubbed, "BINDING", @invoker_binding),
          execution_context: :live,
          amount: 250
        )

      assert [{_, "charge_card", _}] = Invoker.recorded_ctxs()
      assert events(instance, :action_simulated) == []
      assert event!(instance, :action_invoked)
    end

    test "an ash:call callable finds :live in its action context" do
      start!(String.replace(@stubbed, "BINDING", @call_binding), execution_context: :live)

      assert [%{execution_context: :live}] = CallablesRecorder.recorded()
    end
  end

  describe "the compiler" do
    test "an ash:stub compiles onto the node; without one the node is unchanged" do
      stubbed = compile!(String.replace(@stubbed, "BINDING", @invoker_binding))
      assert %{"outputs" => [%{"name" => "approved"}]} = stubbed.graph["nodes"]["Charge"]["stub"]

      plain = compile!(File.read!("test/fixtures/linear.bpmn"))
      refute Map.has_key?(plain.graph["nodes"]["Service_1"], "stub")
    end

    test "an empty ash:stub answers with no outputs" do
      xml =
        @stubbed
        |> String.replace("BINDING", @invoker_binding)
        |> String.replace(~r{<ash:stub>.*</ash:stub>}s, "<ash:stub/>")
        |> String.replace(~r{<ash:promote>.*</ash:promote>}s, "")

      assert compile!(xml).graph["nodes"]["Charge"]["stub"] == %{"outputs" => []}
    end

    for {label, stub, message} <- [
          {"an output with no name", ~s(<ash:output from="1"/>), "needs a name"},
          {"an output with no expression", ~s(<ash:output name="x"/>), "needs a from expression"},
          {"an output named twice",
           ~s(<ash:output name="x" from="1"/><ash:output name="x" from="2"/>),
           "declares 'x' twice"},
          {"an output that is not FEEL", ~s(<ash:output name="x" from="1 +"/>), "not valid FEEL"},
          {"an unknown element", ~s(<ash:fixture name="x"/>),
           "Unknown ash: element 'ash:fixture'"}
        ] do
      test "refuses #{label}" do
        xml =
          @stubbed
          |> String.replace("BINDING", @invoker_binding)
          |> String.replace(~r{<ash:stub>.*</ash:stub>}s, "<ash:stub>#{unquote(stub)}</ash:stub>")
          |> String.replace(~r{<ash:promote>.*</ash:promote>}s, "")

        defn = Definition.create!(%{key: key(), name: "stub", xml: xml})

        assert is_nil(defn.graph)
        assert Enum.any?(defn.errors, &(inspect(&1) =~ unquote(message)))
      end
    end

    test "refuses two stubs on one task" do
      xml =
        @stubbed
        |> String.replace("BINDING", @invoker_binding <> "<ash:stub/>")

      defn = Definition.create!(%{key: key(), name: "stub", xml: xml})
      assert is_nil(defn.graph)
      assert Enum.any?(defn.errors, &(inspect(&1) =~ "more than one ash:stub"))
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp key, do: "ec_#{System.unique_integer([:positive])}"

  defp compile!(xml) do
    defn = Definition.create!(%{key: key(), name: "ec", xml: xml})
    if is_nil(defn.graph), do: raise("compile failed: #{inspect(defn.errors)}")
    defn
  end

  defp start!(xml, opts) do
    {:ok, instance} = start(xml, opts)
    instance
  end

  defp start(xml, opts) do
    defn = Definition.create!(%{key: opts[:key] || key(), name: "ec", xml: xml})
    if is_nil(defn.graph), do: raise("compile failed: #{inspect(defn.errors)}")
    defn = Definition.publish!(defn)

    {:ok, subject} =
      Subject.create!(%{name: "ec", amount: Keyword.get(opts, :amount, 0), is_privileged: false})

    AshBpmn.start_instance(
      AshBpmn.Test.Domain,
      [definition: defn, subject: subject] ++ Keyword.take(opts, [:execution_context])
    )
  end

  # The interpreter alone, for contexts no action can store: what a reader is handed when a
  # field policy hides the column, when it was not loaded, or when there is no instance.
  defp dispatch_service_task(instance) do
    defn = compile!(File.read!("test/fixtures/linear.bpmn"))
    node = defn.graph["nodes"]["Service_1"]

    Interpreter.dispatch(defn.graph, "Service_1", node, %{
      instance: instance,
      token: %{id: Ash.UUID.generate(), fork_id: nil, routing: %{}},
      subject: nil,
      assigns: %{}
    })
  end

  defp reload(instance) do
    Instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^instance.id)
    |> Ash.read_one!(authorize?: false)
  end

  defp tokens(instance) do
    AshBpmn.Test.Token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance.id and node_id == "Service_1")
    |> Ash.read!(authorize?: false)
  end

  defp events(instance, kind) do
    ProcessEvent
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance.id and kind == ^kind)
    |> Ash.read!(authorize?: false)
  end

  defp event!(instance, kind) do
    case events(instance, kind) do
      [event] -> event
      other -> flunk("expected one #{kind} event, got #{length(other)}")
    end
  end

  defp refusal(instance), do: event!(instance, :effect_refused)
end
