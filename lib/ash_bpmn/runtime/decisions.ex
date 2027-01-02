# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.Decisions do
  @moduledoc false
  # Who decided each completed task of an instance, for the host's assignment resolver:
  # `<ash:exclusion who="decided_by:Review_1"/>` is answered from it, so a second review can
  # leave out whoever made the first.

  require Ash.Query

  alias AshBpmn.Scope

  @doc """
  The decisions by node id. A node decided more than once (a loop) answers with its latest.
  """
  @spec by_node(map(), term(), Scope.t()) :: %{String.t() => map()}
  def by_node(resources, instance_id, scope) do
    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance_id and status == :completed)
    |> Ash.Query.sort(updated_at: :asc, id: :asc)
    |> Ash.read!(Scope.engine(scope))
    |> Map.new(fn task ->
      {task.node_id,
       %{task_id: task.id, decided_by_id: task.decided_by_id, outcome: task.outcome}}
    end)
  end
end
