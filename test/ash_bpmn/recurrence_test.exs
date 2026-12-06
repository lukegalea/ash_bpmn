# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.RecurrenceTest do
  @moduledoc """
  A process that declares `ash:recurrence` supersedes its own open run for the same key
  instead of piling up a new one each time (`AshBpmn.Runtime.Recurrence`).

  The negative cases are the point: different keys and different processes never touch each
  other, a claimed task is left with the person holding it, a failed start supersedes
  nothing, a key that cannot be computed refuses the start, and a process that declares
  nothing behaves exactly as before.
  """

  use AshBpmn.DataCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{Definition, FaultInjection, HumanTask, Instance, ProcessEvent}

  @fixture "test/fixtures/recurring_review.bpmn"

  setup do
    TestJobs.clear()
    on_exit(&FaultInjection.clear/0)
    :ok
  end

  describe "a second run for the same key" do
    test "supersedes the open run, cancels its task and says why on both" do
      definition = publish!(File.read!(@fixture))
      owner = Ash.UUID.generate()

      first = start!(definition, subject!(owner))
      [first_task] = tasks_of(first)
      assert first_task.status == :open

      second = start!(definition, subject!(owner))

      first = reload(first)
      assert first.status == :superseded
      assert first.superseded_by_instance_id == second.id
      assert first.superseded_at
      assert reload_task(first_task).status == :cancelled

      assert second.status == :running
      assert second.process_key == definition.key
      assert second.recurrence_key == owner
      assert [%{status: :open}] = tasks_of(second)

      assert [superseded] = events(first, :instance_superseded)
      assert superseded.data["superseded_by_instance_id"] == second.id
      assert superseded.data["reason"] == "superseded by a newer run"

      assert [cancelled] = events(first, :task_cancelled)
      assert cancelled.task_id == first_task.id
      assert cancelled.data["superseded_by_instance_id"] == second.id
      assert cancelled.data["reason"] == "superseded by a newer run"

      assert [started] = events(second, :instance_started)

      assert started.data["recurrence"] == %{
               "key" => owner,
               "superseded_instance_ids" => [first.id],
               "left_running_instance_ids" => []
             }
    end

    test "leaves only the newest task on the person's list" do
      definition = publish!(File.read!(@fixture))
      owner = Ash.UUID.generate()

      for _ <- 1..3, do: start!(definition, subject!(owner))

      assert [task] = AshBpmn.my_tasks(AshBpmn.Test.Domain, principal_ids: [owner])
      assert reload(Ash.get!(Instance, task.instance_id, authorize?: false)).status == :running

      assert definition.key
             |> instances_of()
             |> Enum.map(& &1.status)
             |> Enum.frequencies() == %{running: 1, superseded: 2}
    end
  end

  describe "never supersedes" do
    test "a run for a different key, even of the same process" do
      definition = publish!(File.read!(@fixture))

      first = start!(definition, subject!(Ash.UUID.generate()))
      second = start!(definition, subject!(Ash.UUID.generate()))

      assert reload(first).status == :running
      assert reload(second).status == :running
      assert [%{status: :open}] = tasks_of(first)
      assert [started] = events(second, :instance_started)
      assert started.data["recurrence"]["superseded_instance_ids"] == []
    end

    test "a run of a different process with the same key" do
      owner = Ash.UUID.generate()
      first = start!(publish!(File.read!(@fixture)), subject!(owner))
      second = start!(publish!(File.read!(@fixture)), subject!(owner))

      assert reload(first).status == :running
      assert reload(second).status == :running
    end

    test "a run whose task someone has claimed; the new run starts beside it and says so" do
      definition = publish!(File.read!(@fixture))
      owner = Ash.UUID.generate()

      first = start!(definition, subject!(owner))
      [task] = tasks_of(first)
      AshBpmn.claim_task!(task, actor: %{id: owner})

      second = start!(definition, subject!(owner))

      assert reload(first).status == :running
      assert reload_task(task).status == :claimed
      assert events(first, :instance_superseded) == []
      assert reload(second).status == :running

      assert [started] = events(second, :instance_started)
      assert started.data["recurrence"]["superseded_instance_ids"] == []
      assert started.data["recurrence"]["left_running_instance_ids"] == [first.id]
    end
  end

  test "a start that fails supersedes nothing" do
    definition = publish!(File.read!(@fixture))
    owner = Ash.UUID.generate()
    first = start!(definition, subject!(owner))
    [task] = tasks_of(first)

    # The successor's `:instance_started` event is written after the supersede, in the same
    # step: failing it fails the start after the earlier run was already wound down.
    FaultInjection.fail_event!(:instance_started)

    assert {:error, _} =
             AshBpmn.start_instance(AshBpmn.Test.Domain,
               definition: definition,
               subject: subject!(owner)
             )

    assert reload(first).status == :running
    assert reload(first).superseded_by_instance_id == nil
    assert reload_task(task).status == :open
    assert events(first, :instance_superseded) == []
    assert [_only_the_first] = instances_of(definition.key)
  end

  test "a key that evaluates to null refuses the start and starts nothing" do
    definition = publish!(File.read!(@fixture))

    assert {:error, %ArgumentError{message: message}} =
             AshBpmn.start_instance(AshBpmn.Test.Domain,
               definition: definition,
               subject: subject!(nil)
             )

    assert message =~ "ash:recurrence key"
    assert instances_of(definition.key) == []
  end

  test "a process that declares no recurrence piles up runs as it always did" do
    xml =
      @fixture
      |> File.read!()
      |> String.replace(
        ~r/<bpmn2:extensionElements>\s*<ash:recurrence[^>]*\/>\s*<\/bpmn2:extensionElements>/,
        ""
      )

    definition = publish!(xml)
    refute Map.has_key?(definition.graph, "recurrence")
    owner = Ash.UUID.generate()

    first = start!(definition, subject!(owner))
    second = start!(definition, subject!(owner))

    assert reload(first).status == :running
    assert reload(second).status == :running
    assert reload(second).recurrence_key == nil
    assert [started] = events(second, :instance_started)
    refute Map.has_key?(started.data, "recurrence")
  end

  describe "compiling ash:recurrence" do
    test "a declaration compiles into the graph" do
      graph = AshBpmn.Compiler.compile!(File.read!(@fixture))

      assert graph["recurrence"] == %{
               "key" => %{"language" => "feel", "text" => "subject.created_by_id"},
               "mode" => "supersede"
             }
    end

    test "a malformed declaration is refused, naming the process" do
      for {element, message} <- [
            {~s(<ash:recurrence mode="supersede"/>), "has no key"},
            {~s(<ash:recurrence key="subject.created_by_id"/>), ~s(needs mode="supersede")},
            {~s(<ash:recurrence key="subject.created_by_id" mode="skip"/>),
             ~s(needs mode="supersede")},
            {~s(<ash:recurrence key="subject.(" mode="supersede"/>), "not valid FEEL"},
            {~s(<ash:recurrence key="subject.id" mode="supersede" every="day"/>),
             "unknown attribute(s) every"},
            {~s(<ash:recurrence key="subject.id" mode="supersede"/><ash:recurrence key="subject.id" mode="supersede"/>),
             "more than one ash:recurrence"}
          ] do
        xml =
          @fixture
          |> File.read!()
          |> String.replace(~r/<ash:recurrence[^>]*\/>/, element)

        assert {:error, errors} = AshBpmn.Compiler.compile(xml)

        assert Enum.any?(
                 errors,
                 &(&1.path == "Process_recurring_review" and &1.message =~ message)
               ),
               "#{element}: #{inspect(errors)}"
      end
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp publish!(xml) do
    k = "rec_#{System.unique_integer([:positive])}"
    defn = Definition.create!(%{key: k, name: k, xml: xml})
    if is_nil(defn.graph), do: raise("compile failed: #{inspect(defn.errors)}")
    Definition.publish!(defn)
  end

  defp subject!(created_by_id) do
    {:ok, subject} =
      AshBpmn.Test.Subject.create!(%{
        name: "recurring",
        amount: 0,
        is_privileged: false,
        created_by_id: created_by_id
      })

    subject
  end

  defp start!(definition, subject) do
    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain, definition: definition, subject: subject)

    instance
  end

  defp read(resource, filter) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(^filter)
    |> Ash.read!(authorize?: false)
  end

  defp reload(instance), do: hd(read(Instance, id: instance.id))
  defp reload_task(task), do: hd(read(HumanTask, id: task.id))
  defp tasks_of(instance), do: read(HumanTask, instance_id: instance.id)
  defp instances_of(process_key), do: read(Instance, process_key: process_key)
  defp events(instance, kind), do: read(ProcessEvent, instance_id: instance.id, kind: kind)
end
