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

  alias AshBpmn.{
    Candidacy,
    CandidateUnchecked,
    Config,
    DefinitionLoader,
    Scope,
    Subject,
    SubjectUnreadable
  }

  alias AshBpmn.Runtime.Decisions

  @type act :: :claim | :complete | :delegate | :receive

  @doc """
  Returns `:ok` when the host says `principal` still qualifies, or when it does not implement
  the callback. Raises `ArgumentError` when the host refuses them, and
  `AshBpmn.CandidateUnchecked` when the question got no answer.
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

        {:unchecked, reason} ->
          raise CandidateUnchecked, principal: principal, task_id: task.id, reason: reason
      end
    else
      :ok
    end
  rescue
    # Nobody was asked: a refusal would say something about the person that is not known.
    e in SubjectUnreadable ->
      reraise CandidateUnchecked,
              [principal: principal, task_id: task.id, reason: e],
              __STACKTRACE__
  end

  # Wraps the host's callback and nothing else.
  defp ask(resolver, candidacy, ctx) do
    case resolver.still_candidate(candidacy, ctx) do
      :ok -> :ok
      # What a host's own read returns when it fails, handed on: no answer about the person.
      {:error, %{__exception__: true} = exception} -> {:unchecked, exception}
      {:error, reason} -> {:refused, words(reason)}
      other -> {:unchecked, {:answer, other}}
    end
  rescue
    exception -> {:unchecked, exception}
  catch
    kind, value -> {:unchecked, {kind, value}}
  end

  defp words(reason) when is_binary(reason), do: reason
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

  # `:subject`, `:decisions`, `:tenant`, `:instance` and `:routing` are under the keys
  # `candidates/2` gets them by, so a host can resolve the clauses again with this context.
  defp context(_resources, %{instance_id: nil} = task, scope) do
    %{
      tenant: scope.tenant,
      instance: nil,
      subject: subject(task, scope, []),
      decisions: %{},
      candidate_specs: nil,
      routing: %{}
    }
  end

  defp context(resources, task, scope) do
    instance = by_id!(resources.instance, task.instance_id, scope)

    definition =
      DefinitionLoader.load!(resources.definition, instance.definition_id, instance, scope)

    node = get_in(definition.graph, ["nodes", task.node_id]) || %{}
    token = task.token_id && by_id!(resources.token, task.token_id, scope)

    %{
      tenant: scope.tenant,
      instance: instance,
      subject: subject(instance, scope, node["load"] || []),
      decisions: Decisions.by_node(resources, instance.id, scope),
      candidate_specs: node["candidates"] || [],
      routing: (token && token.routing) || %{}
    }
  end

  # A type that names no module never had a record to read, and a later attempt finds none
  # either: nil, as for a record that is gone.
  defp subject(record, scope, load) do
    Subject.load(record, scope, load)
  rescue
    e in SubjectUnreadable ->
      if e.reason == :no_such_module, do: nil, else: reraise(e, __STACKTRACE__)
  end

  defp by_id!(resource, id, scope) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(Scope.engine(scope))
  end
end
