# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Standing do
  @moduledoc false
  # Asks the host, at each act on a task, whether the person still qualifies
  # (`c:AshBpmn.AssignmentResolver.still_candidate/2`).
  #
  # Called inside the act's step, after the engine's locks and the re-read of the task, so the
  # host's answer and the write commit together. `AshBpmn.Candidacy` has already matched the
  # rows or the holder; this narrows that answer and never widens it.

  require Ash.Query

  alias AshBpmn.{Candidacy, Config, DefinitionLoader, Scope}

  @type act :: :claim | :complete | :delegate | :receive

  @doc """
  Returns `:ok` when the host says `principal` still qualifies, or when it does not implement
  the callback. Raises `ArgumentError` for any other answer, an error or a raise included.
  """
  @spec ensure!(map(), map(), Candidacy.principals(), map(), act(), Scope.t()) :: :ok
  def ensure!(resources, task, principals, principal, act, scope) do
    resolver = Config.assignment_resolver!()

    if Code.ensure_loaded?(resolver) and function_exported?(resolver, :still_candidate, 2) do
      candidacy = %{
        act: act,
        principal: principal,
        task: task,
        candidates: candidates(resources, task, principals, scope)
      }

      case ask(resolver, candidacy, context(resources, task, scope)) do
        :ok ->
          :ok

        {:refused, why} ->
          raise ArgumentError,
                "#{principal.type} #{principal.id} no longer qualifies for task #{task.id}: #{why}"
      end
    else
      :ok
    end
  end

  # Wraps the host's callback and nothing else.
  defp ask(resolver, candidacy, ctx) do
    case resolver.still_candidate(candidacy, ctx) do
      :ok -> :ok
      {:error, reason} -> {:refused, words(reason)}
      other -> {:refused, "still_candidate/2 answered #{inspect(other, limit: 5)}, not :ok"}
    end
  rescue
    exception -> {:refused, "still_candidate/2 raised: #{Exception.message(exception)}"}
  catch
    kind, value -> {:refused, "still_candidate/2 ended by #{kind}: #{inspect(value, limit: 5)}"}
  end

  defp words(reason) when is_binary(reason), do: reason
  defp words(%{__exception__: true} = exception), do: Exception.message(exception)
  defp words(reason), do: inspect(reason, limit: 5)

  defp candidates(resources, task, principals, scope) do
    source = sources(resources, task, scope)

    resources.task_candidate
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(task_id == ^task.id)
    |> Ash.Query.filter(^Candidacy.row_names(principals))
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read!(Scope.engine(scope))
    |> Enum.map(fn row ->
      %{
        type: row.principal_type,
        id: row.principal_id,
        basis: row.basis,
        source: source.({to_string(row.principal_type), row.principal_id})
      }
    end)
  end

  # What wrote a row, read from the task's events: they say it for every task, one created
  # before rows had a basis included.
  defp sources(resources, task, scope) do
    events =
      resources.process_event
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        task_id == ^task.id and kind in [:task_escalated, :no_eligible_candidate]
      )
      |> Ash.read!(Scope.engine(scope))

    escalated =
      for %{kind: :task_escalated, data: data} <- events,
          added <- data["added"] || [],
          into: MapSet.new(),
          do: {added["type"], added["id"]}

    created =
      if Enum.any?(events, &(&1.kind == :no_eligible_candidate)), do: :fallback, else: :clause

    fn principal -> if principal in escalated, do: :escalation, else: created end
  end

  defp context(_resources, %{instance_id: nil}, scope),
    do: %{tenant: scope.tenant, instance: nil, candidate_specs: nil, routing: %{}}

  defp context(resources, task, scope) do
    instance = by_id!(resources.instance, task.instance_id, scope)

    definition =
      DefinitionLoader.load!(resources.definition, instance.definition_id, instance, scope)

    token = task.token_id && by_id!(resources.token, task.token_id, scope)

    %{
      tenant: scope.tenant,
      instance: instance,
      candidate_specs: get_in(definition.graph, ["nodes", task.node_id, "candidates"]) || [],
      routing: (token && token.routing) || %{}
    }
  end

  defp by_id!(resource, id, scope) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(Scope.engine(scope))
  end
end
