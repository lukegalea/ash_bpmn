# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.CheckTest do
  # Not async: one describe swaps the Mix shell, which is global.
  use ExUnit.Case, async: false

  alias AshBpmn.Check

  @fixtures Path.join(__DIR__, "../../test/fixtures")

  defp read_fixture(name), do: Path.join(@fixtures, name) |> File.read!()

  describe "a linear process" do
    test "is proved, with every marking counted" do
      proof = Check.check(read_fixture("linear.bpmn"))

      assert proof.verdict == :proved
      assert proof.violations == []
      # the end event's absorbing firing is the second edge; the two states are
      # the markings after the start and after the task fire
      assert proof.stats.states == 2
      assert proof.stats.edges == 2
      assert proof.stats.depth == 2
    end
  end

  describe "an exclusive split whose branches converge on a parallel join" do
    test "is violated with a deadlock whose witness ends at the join" do
      proof = Check.check(deadlock_xml())

      assert proof.verdict == :violated
      assert [%{invariant: :deadlock} = violation] = proof.violations
      assert List.last(violation.witness) == "Join_1"
      assert violation.detail =~ "no enabled node"
      assert violation.detail =~ "Join_1"
    end
  end

  describe "a human task no reachable marking enables" do
    test "is violated with the node as the witness" do
      proof =
        Check.check(%{
          "start" => "Start_1",
          "nodes" => %{
            "Start_1" => %{"type" => "startEvent"},
            "Task_1" => %{"type" => "serviceTask"},
            "End_1" => %{"type" => "endEvent"},
            "Human_1" => %{"type" => "userTask"}
          },
          "flows" => %{
            "Flow_1" => %{"from" => "Start_1", "to" => "Task_1"},
            "Flow_2" => %{"from" => "Task_1", "to" => "End_1"}
          }
        })

      assert proof.verdict == :violated
      assert [%{invariant: :reachability} = violation] = proof.violations
      assert violation.witness == ["Human_1"]
      assert violation.detail =~ "no incoming sequence flow"
    end
  end

  describe "what cannot be checked is never proved" do
    test "an invariant that does not exist raises" do
      xml = read_fixture("linear.bpmn")

      for invariants <- [[:deadlocks], [], nil, [:deadlock, :liveness]] do
        assert_raise ArgumentError, ~r/invariants/, fn ->
          Check.check(xml, invariants: invariants)
        end
      end
    end

    test "reachability alone is unknown on a graph that deadlocks" do
      proof = Check.check(deadlock_xml(), invariants: [:reachability])
      assert proof.verdict == :unknown
      assert proof.stats.detail =~ "stopped at a deadlock"
    end
  end

  describe "the task's exit code" do
    @describetag :tmp_dir

    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
    end

    defp exit_code(tmp_dir, xml, args \\ []) do
      path = Path.join(tmp_dir, "a.bpmn")
      File.write!(path, xml)
      if Mix.Tasks.AshBpmn.Check.run([path | args]) == :ok, do: 0
    catch
      :exit, {:shutdown, code} -> code
    end

    test "is 0 proved, 1 violated and 2 when the document does not compile", %{tmp_dir: dir} do
      assert exit_code(dir, read_fixture("linear.bpmn")) == 0
      assert exit_code(dir, deadlock_xml()) == 1
      assert exit_code(dir, "<definitions/>") == 2
      assert_received {:mix_shell, :error, ["the document does not compile" <> _]}
    end

    test "refuses an invariant that does not exist", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/unknown invariant "deadlok"/, fn ->
        exit_code(dir, read_fixture("linear.bpmn"), ["--invariants", "deadlok"])
      end
    end
  end

  describe "boundary events" do
    test "a user task behind an error boundary is reachable" do
      xml =
        "call_error_boundary.bpmn"
        |> read_fixture()
        |> String.replace(
          ~r|<bpmn2:serviceTask id="NotifyGp".*?taskConfig action="notify_gp"/>|s,
          """
          <bpmn2:userTask id="NotifyGp" name="Tell the GP">
            <bpmn2:extensionElements>
              <ash:taskConfig>
                <ash:candidates><ash:candidate kind="role" of="gp"/></ash:candidates>
                <ash:outcomes><ash:outcome name="told"/></ash:outcomes>
              </ash:taskConfig>
          """
        )
        |> String.replace(
          ~r|(<bpmn2:outgoing>Flow_4</bpmn2:outgoing>\s*)</bpmn2:serviceTask>|,
          "\\1</bpmn2:userTask>"
        )

      assert {:ok, %{"nodes" => %{"NotifyGp" => %{"type" => "userTask"}}}} =
               AshBpmn.Compiler.compile(xml)

      assert %{verdict: :proved} = Check.check(xml)
    end

    test "a user task nothing enables is still reported, beside one behind a boundary" do
      graph =
        boundary_graph(true)
        |> put_in(["nodes", "Orphan"], %{"type" => "userTask"})

      assert %{verdict: :violated, violations: [%{witness: ["Orphan"]}]} = Check.check(graph)
    end

    test "a user task behind the boundary of an activity that is never reached is reported" do
      graph = update_in(boundary_graph(true)["flows"], &Map.delete(&1, "Flow_in"))

      assert %{verdict: :violated, violations: violations} =
               Check.check(graph, invariants: [:reachability])

      assert Enum.map(violations, & &1.witness) == [["Late"]]
    end

    test "a deadlock only a boundary leads to is found, with the boundary in the witness" do
      graph =
        boundary_graph(true)
        |> put_in(["nodes", "Join"], %{"type" => "parallelGateway"})
        |> put_in(["flows", "Flow_out"], %{"from" => "Late", "to" => "Join"})
        |> put_in(["flows", "Flow_never"], %{"from" => "Orphan", "to" => "Join"})
        |> put_in(["nodes", "Orphan"], %{"type" => "serviceTask"})

      assert %{verdict: :violated, violations: [%{invariant: :deadlock} = violation]} =
               Check.check(graph)

      assert violation.witness == ["Boundary", "Late", "Join"]
    end

    test "a non-interrupting boundary leaves the activity its token and fires once per token" do
      # a second firing would add a token on every round, and the search would not end
      assert %{verdict: :proved, stats: %{states: 9}} = Check.check(boundary_graph(false))
      assert %{verdict: :proved, stats: %{states: 4}} = Check.check(boundary_graph(true))
    end

    test "a boundary whose path returns to its activity takes a new token each time" do
      graph = put_in(boundary_graph(true)["flows"]["Flow_out"]["to"], "Work")
      assert %{verdict: :proved} = Check.check(graph)

      # non-interrupting, each round starts another token beside the ones there
      graph = put_in(boundary_graph(false)["flows"]["Flow_out"]["to"], "Work")
      assert %{verdict: :bounded} = Check.check(graph, max_states: 50)
    end
  end

  # Start -> Work -> End_1, and Boundary on Work -> Late (a user task) -> End_2
  defp boundary_graph(interrupting?) do
    %{
      "start" => "Start",
      "nodes" => %{
        "Start" => %{"type" => "startEvent"},
        "Work" => %{"type" => "callActivity"},
        "Boundary" => %{"type" => "boundaryEvent", "interrupting" => interrupting?},
        "Late" => %{"type" => "userTask"},
        "End_1" => %{"type" => "endEvent"},
        "End_2" => %{"type" => "endEvent"}
      },
      "flows" => %{
        "Flow_in" => %{"from" => "Start", "to" => "Work"},
        "Flow_done" => %{"from" => "Work", "to" => "End_1"},
        "Flow_late" => %{"from" => "Boundary", "to" => "Late"},
        "Flow_out" => %{"from" => "Late", "to" => "End_2"}
      },
      "boundaries" => %{"Work" => ["Boundary"]}
    }
  end

  describe "a chain longer than the state cap" do
    test "is bounded, never proved" do
      proof = Check.check(chain_xml(), max_states: 3)

      assert proof.verdict == :bounded
      assert proof.stats.states == 3
      assert proof.stats.reason == :max_states
    end
  end

  defp deadlock_xml do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_1" targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="Process_deadlock" name="Deadlock" isExecutable="true">
        <bpmn2:startEvent id="Start_1" name="Start">
          <bpmn2:outgoing>Flow_1</bpmn2:outgoing>
        </bpmn2:startEvent>

        <bpmn2:exclusiveGateway id="Gateway_1" name="Choose?" default="Flow_b">
          <bpmn2:incoming>Flow_1</bpmn2:incoming>
          <bpmn2:outgoing>Flow_a</bpmn2:outgoing>
          <bpmn2:outgoing>Flow_b</bpmn2:outgoing>
        </bpmn2:exclusiveGateway>

        <bpmn2:serviceTask id="Task_A" name="A">
          <bpmn2:extensionElements><ash:taskConfig action="a"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_a</bpmn2:incoming>
          <bpmn2:outgoing>Flow_c</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:serviceTask id="Task_B" name="B">
          <bpmn2:extensionElements><ash:taskConfig action="b"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_b</bpmn2:incoming>
          <bpmn2:outgoing>Flow_d</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:parallelGateway id="Join_1" name="Join">
          <bpmn2:incoming>Flow_c</bpmn2:incoming>
          <bpmn2:incoming>Flow_d</bpmn2:incoming>
          <bpmn2:outgoing>Flow_e</bpmn2:outgoing>
        </bpmn2:parallelGateway>

        <bpmn2:endEvent id="End_1" name="End">
          <bpmn2:incoming>Flow_e</bpmn2:incoming>
        </bpmn2:endEvent>

        <bpmn2:sequenceFlow id="Flow_1" sourceRef="Start_1" targetRef="Gateway_1"/>
        <bpmn2:sequenceFlow id="Flow_a" sourceRef="Gateway_1" targetRef="Task_A">
          <bpmn2:conditionExpression xsi:type="bpmn2:tFormalExpression">true</bpmn2:conditionExpression>
        </bpmn2:sequenceFlow>
        <bpmn2:sequenceFlow id="Flow_b" sourceRef="Gateway_1" targetRef="Task_B"/>
        <bpmn2:sequenceFlow id="Flow_c" sourceRef="Task_A" targetRef="Join_1"/>
        <bpmn2:sequenceFlow id="Flow_d" sourceRef="Task_B" targetRef="Join_1"/>
        <bpmn2:sequenceFlow id="Flow_e" sourceRef="Join_1" targetRef="End_1"/>
      </bpmn2:process>
    </bpmn2:definitions>
    """
  end

  defp chain_xml do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_1" targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="Process_chain" name="Chain" isExecutable="true">
        <bpmn2:startEvent id="Start_1" name="Start">
          <bpmn2:outgoing>Flow_0</bpmn2:outgoing>
        </bpmn2:startEvent>

        <bpmn2:serviceTask id="Task_1" name="One">
          <bpmn2:extensionElements><ash:taskConfig action="one"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_0</bpmn2:incoming>
          <bpmn2:outgoing>Flow_1</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:serviceTask id="Task_2" name="Two">
          <bpmn2:extensionElements><ash:taskConfig action="two"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_1</bpmn2:incoming>
          <bpmn2:outgoing>Flow_2</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:serviceTask id="Task_3" name="Three">
          <bpmn2:extensionElements><ash:taskConfig action="three"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_2</bpmn2:incoming>
          <bpmn2:outgoing>Flow_3</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:serviceTask id="Task_4" name="Four">
          <bpmn2:extensionElements><ash:taskConfig action="four"/></bpmn2:extensionElements>
          <bpmn2:incoming>Flow_3</bpmn2:incoming>
          <bpmn2:outgoing>Flow_4</bpmn2:outgoing>
        </bpmn2:serviceTask>

        <bpmn2:endEvent id="End_1" name="End">
          <bpmn2:incoming>Flow_4</bpmn2:incoming>
        </bpmn2:endEvent>

        <bpmn2:sequenceFlow id="Flow_0" sourceRef="Start_1" targetRef="Task_1"/>
        <bpmn2:sequenceFlow id="Flow_1" sourceRef="Task_1" targetRef="Task_2"/>
        <bpmn2:sequenceFlow id="Flow_2" sourceRef="Task_2" targetRef="Task_3"/>
        <bpmn2:sequenceFlow id="Flow_3" sourceRef="Task_3" targetRef="Task_4"/>
        <bpmn2:sequenceFlow id="Flow_4" sourceRef="Task_4" targetRef="End_1"/>
      </bpmn2:process>
    </bpmn2:definitions>
    """
  end
end
