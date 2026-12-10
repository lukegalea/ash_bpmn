# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Changes.StartProcess do
  @moduledoc """
  An Ash change that starts a published process with the action's record as its subject.

  The record is written first, then the process starts in the same transaction, so the record
  and its process commit together or not at all. If the process cannot start, the action fails
  and nothing is written: with no published definition for the key, with a tenant the
  resources refuse, or with an execution context that is not one of the four.

      create :open do
        accept [:name, :ocid]

        change {AshBpmn.Changes.StartProcess,
                process: "tendering",
                correlation: :ocid,
                started_by: :opened_by_id,
                execution_context: :live}
      end

  ## Options

    * `:process` — the key of the published process (required). It is resolved the way
      `AshBpmn.start_instance/2` resolves any key, through the host's
      `AshBpmn.DefinitionLoader` when it implements `resolve/3`.
    * `:correlation` — an attribute of the record whose value becomes the instance's
      correlation id (optional).
    * `:started_by` — an attribute of the record that names who is accountable for the
      process (optional). Without it the actor's id is used, and an actor with no id leaves it
      empty.
    * `:execution_context` — `:live`, `:scenario`, `:eval` or `:shadow` (required). It is
      explicit so nothing is started live by default, and an action's own
      `:execution_context` context value wins over it, so a scenario or an evaluation run
      that calls the action never starts live work. A context value that is not one of the
      four fails the action; it is never replaced by this option.

  The tenant is the changeset's, or else the value of the record's multitenancy attribute.
  The instance starts in the first configured domain that has the BPMN resources, the one the
  task operations use.

  The action's transaction is wrapped so that the first step of the process waits for it to
  commit. Ash logs a warning when an action with such a wrapper is called inside another
  transaction, so call these actions at the top level, or silence the warning as the host
  chooses. A bulk create or update of such an action runs one record at a time.

  An update action that uses this change needs `require_atomic? false`, as with any change
  that runs after the action.

  Not covered, on purpose: a guard on whether the row was inserted or an existing one
  returned, a reload of the subject, an actor other than the action's, and a template for the
  correlation id. A start that needs one of those is written by the host.
  """

  use Ash.Resource.Change

  alias AshBpmn.ExecutionContext
  alias AshBpmn.Runtime.{DomainResolver, Step}

  @impl true
  def init(opts) do
    with {:ok, _process} <- fetch_process(opts),
         {:ok, context} <- fetch_context(opts),
         :ok <- check_attribute(opts, :correlation),
         :ok <- check_attribute(opts, :started_by) do
      {:ok, Keyword.put(opts, :execution_context, context)}
    end
  end

  @impl true
  def change(changeset, opts, context) do
    changeset
    # The first advance runs in inline test mode once the outermost step commits. Marking the
    # action's own transaction as that step makes it wait for the action to commit, as a real
    # job does, so it never runs ahead of what the action writes after this change.
    |> Ash.Changeset.around_transaction(fn changeset, callback ->
      Step.boundary(fn -> callback.(changeset) end)
    end)
    |> Ash.Changeset.after_action(fn changeset, record ->
      start(changeset, record, opts, context.actor)
    end)
  end

  defp start(changeset, record, opts, actor) do
    process = Keyword.fetch!(opts, :process)

    with {:ok, execution_context} <- execution_context(changeset, opts),
         {:ok, _instance} <-
           AshBpmn.start_instance(DomainResolver.domain!(),
             process: process,
             subject: record,
             actor: actor,
             tenant: tenant(changeset, record),
             started_by_id: attribute(record, opts[:started_by]),
             correlation_id: attribute(record, opts[:correlation]),
             execution_context: execution_context
           ) do
      {:ok, record}
    else
      {:error, reason} ->
        {:error,
         Ash.Error.Changes.InvalidChanges.exception(
           message: "cannot start process #{process}: #{describe(reason)}"
         )}
    end
  end

  defp execution_context(changeset, opts) do
    case ExecutionContext.from_context(changeset.context) do
      {:ok, context} -> {:ok, context}
      {:error, :missing} -> {:ok, Keyword.fetch!(opts, :execution_context)}
      {:error, :unknown} -> {:error, "the action's execution context is not one of the four"}
    end
  end

  defp tenant(changeset, record) do
    changeset.tenant ||
      attribute(record, Ash.Resource.Info.multitenancy_attribute(changeset.resource))
  end

  defp attribute(_record, nil), do: nil
  defp attribute(record, name), do: Map.get(record, name)

  defp describe(%{__exception__: true} = exception), do: Exception.message(exception)
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)

  defp fetch_process(opts) do
    case Keyword.get(opts, :process) do
      key when is_binary(key) and key != "" -> {:ok, key}
      other -> {:error, "StartProcess needs :process, a process key; got #{inspect(other)}"}
    end
  end

  defp fetch_context(opts) do
    case ExecutionContext.cast(Keyword.get(opts, :execution_context)) do
      {:ok, context} ->
        {:ok, context}

      {:error, _problem} ->
        {:error,
         "StartProcess needs an explicit :execution_context, one of " <>
           inspect(ExecutionContext.values()) <>
           "; got #{inspect(Keyword.get(opts, :execution_context))}"}
    end
  end

  defp check_attribute(opts, option) do
    case Keyword.get(opts, option) do
      nil -> :ok
      name when is_atom(name) -> :ok
      other -> {:error, "StartProcess :#{option} is an attribute name; got #{inspect(other)}"}
    end
  end
end
