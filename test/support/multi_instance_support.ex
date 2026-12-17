# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.MultiInstanceSupport do
  @moduledoc """
  Starts the processes the multi-instance tests share, and reads what became of them.
  """

  require Ash.Query

  alias AshBpmn.Test.{Definition, HumanTask, Instance, Invoker, ProcessEvent, Resolver}
  alias AshBpmn.Test.{Subject, Token}

  @doc "One approval per id, and then a gateway on the outcome. `edit` may change the document."
  def start_approvals!(ids, edit \\ & &1),
    do: "multi_instance_approval.bpmn" |> read!() |> edit.() |> start!(ids)

  @doc "One child process per id. `child` is a fixture."
  def start_calls!(ids, child) do
    key = key()
    child |> read!() |> publish!(key)

    "multi_instance_call.bpmn" |> read!() |> String.replace("CHILD_KEY", key) |> start!(ids)
  end

  def publish!(xml, key \\ key()) do
    definition = Definition.create!(%{key: key, name: key, xml: xml})
    if is_nil(definition.graph), do: raise("compile failed: #{inspect(definition.errors)}")
    Definition.publish!(definition)
  end

  def complete(task, outcome),
    do: AshBpmn.complete_task(task, outcome: outcome, actor: approver())

  def complete!(task, outcome) do
    {:ok, completed} = complete(task, outcome)
    completed
  end

  def tasks(instance),
    do:
      HumanTask
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.read!()

  def children(instance),
    do:
      Instance
      |> Ash.Query.filter(parent_instance_id == ^instance.id)
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.read!()

  def tokens(instance, node_id),
    do:
      Token
      |> Ash.Query.filter(instance_id == ^instance.id and node_id == ^node_id)
      |> Ash.read!()

  @doc "The tokens that each ran the activity for one element."
  def elements(instance, node_id),
    do: instance |> tokens(node_id) |> Enum.reject(&is_nil(&1.fork_id))

  def events(instance, kind),
    do:
      ProcessEvent
      |> Ash.Query.filter(instance_id == ^instance.id and kind == ^kind)
      |> Ash.read!()

  @doc "The actions run so far, in order."
  def invoked, do: Enum.map(Invoker.recorded_calls(), &elem(&1, 1))

  def status(instance), do: Ash.reload!(instance).status

  defp approver, do: %{id: Resolver.role_member("approver")}

  defp start!(xml, ids) do
    {:ok, subject} =
      Subject.create!(%{name: "mi", amount: 0, is_privileged: true, property_ids: ids})

    {:ok, instance} =
      AshBpmn.start_instance(AshBpmn.Test.Domain,
        execution_context: :live,
        definition: publish!(xml),
        subject: subject
      )

    instance
  end

  defp read!(fixture), do: File.read!("test/fixtures/#{fixture}")
  defp key, do: "mi_#{System.unique_integer([:positive])}"
end
