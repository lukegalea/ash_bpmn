# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.Recurrence do
  @moduledoc """
  A recurring process replaces its own open run instead of piling up a new one each time.

  A process started on a schedule (a daily brief, a weekly review) opens a new instance every
  run, and each instance opens its human task. When nobody decides the old ones they
  accumulate: the person they wait on finds the same question asked forty times. A process
  that declares `ash:recurrence` says what one recurring thing is, and a new run supersedes
  the earlier run still open for it:

      <bpmn2:process id="Process_daily" isExecutable="true">
        <bpmn2:extensionElements>
          <ash:recurrence key="subject.owner_id" mode="supersede"/>
        </bpmn2:extensionElements>

  ## What "the same recurring thing" is

  Two instances are runs of one recurring thing when they run the same process key (any
  version, any copy of the definition), in the same tenant, in the same execution context
  (`AshBpmn.ExecutionContext`), and their `key` expression gave the same value at start. A
  `:scenario`, `:eval` or `:shadow` run never ends a `:live` run's open work, nor the other
  way round. The expression is FEEL over the subject, so a host says "per
  owner", "per account" or "per subject" in the diagram, and two different keys never touch
  each other. A key that evaluates to null, or to something that is not a string or a number,
  refuses the start: a run that cannot say what it recurs for cannot be told apart from any
  other, and guessing would supersede the wrong one.

  ## What superseding does

  In the start's own transaction, after the new instance exists:

    * each earlier `:running` instance with the same process key and recurrence key becomes
      `:superseded`, with `superseded_by_instance_id` naming the new run;
    * its live tokens are killed, and its open tasks are cancelled with their clocks;
    * the instances its call activities started are cancelled with it, as a cancel would;
    * it gets an `:instance_superseded` event, and each task it cancelled gets a
      `:task_cancelled` event, both carrying `"reason" => "superseded by a newer run"` and
      `"superseded_by_instance_id"`.

  The new run's `:instance_started` event records the key and what it superseded. One start
  takes a transaction-scoped advisory lock on the key first, so two starts for one key at the
  same moment run one after the other and the second supersedes the first.

  A start that fails supersedes nothing: the supersede is in the start's transaction and rolls
  back with it.

  ## A claimed task is not superseded

  A task someone has claimed is work in progress. Ending it under them, because a schedule
  ticked, would discard what they were doing without telling them. So an earlier run with a
  claimed task (in it or in any instance its call activities started) is left running, and the
  new run starts beside it. The new run's `:instance_started` event lists it under
  `"left_running_instance_ids"`, so the choice is visible rather than silent. Once that task
  is completed or released, the next run supersedes whatever is still open.
  """

  require Ash.Query

  alias AshBpmn.Feel
  alias AshBpmn.LockOrder
  alias AshBpmn.Runtime.CallTree
  alias AshBpmn.Scope
  alias AshBpmn.Subject

  @reason "superseded by a newer run"

  # The advisory lock's class half, a fixed name hashed the way the trigger sweep hashes its
  # own, so the two lock spaces never collide.
  @lock_crc :erlang.crc32("ash_bpmn_recurrence")
  @lock_class if @lock_crc >= 0x80000000, do: @lock_crc - 0x1_0000_0000, else: @lock_crc

  @doc """
  The recurrence key a new instance of `definition` runs for: `{:ok, nil}` when the process
  declares no recurrence, `{:ok, key}` when it does, `{:error, message}` when the key cannot
  be computed.
  """
  @spec key(map(), map(), Scope.t()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def key(definition, subject_ref, scope) do
    case get_in(definition.graph || %{}, ["recurrence", "key"]) do
      nil -> {:ok, nil}
      expression -> evaluate(definition, expression, subject_ref, scope)
    end
  end

  defp evaluate(definition, expression, subject_ref, scope) do
    subject = Subject.load(subject_ref, scope)
    context = %{"subject" => Feel.to_feel_value(subject)}

    case Feel.evaluate(expression, context) do
      {:ok, value} ->
        case normalize(value) do
          {:ok, key} ->
            {:ok, key}

          :error ->
            {:error,
             "the ash:recurrence key of #{definition.key} (#{Feel.print(expression)}) gave " <>
               "#{inspect(value)}; a recurring start needs a string or a number to know " <>
               "which earlier run it replaces"}
        end

      {:error, reason} ->
        {:error, "the ash:recurrence key of #{definition.key} could not be evaluated: #{reason}"}
    end
  end

  defp normalize(value) when is_binary(value) do
    if String.trim(value) == "", do: :error, else: {:ok, value}
  end

  defp normalize(%Decimal{} = value),
    do: {:ok, value |> Decimal.normalize() |> Decimal.to_string()}

  defp normalize(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp normalize(_value), do: :error

  @doc """
  Takes the key's advisory lock for the rest of the current transaction, after the host's own
  (`AshBpmn.LockOrder`). Call it inside the start's transaction, before reading the open runs.
  """
  @spec lock!(map(), Scope.t(), String.t(), String.t()) :: :ok
  def lock!(resources, scope, process_key, key) do
    :ok = LockOrder.host_lock!(scope.tenant)
    repo = AshPostgres.DataLayer.Info.repo(resources.instance)
    hash = {scope.tenant, process_key, key} |> :erlang.term_to_binary() |> :erlang.crc32()
    hash = if hash >= 0x80000000, do: hash - 0x1_0000_0000, else: hash

    repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, hash])
    :ok
  end

  @doc """
  Supersedes the earlier open runs of `successor`'s recurring thing, inside the start's
  transaction. Returns what it did, for the successor's `:instance_started` event.
  """
  @spec supersede_open!(map(), map(), Scope.t()) :: map()
  def supersede_open!(resources, successor, scope) do
    open =
      resources.instance
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        process_key == ^successor.process_key and recurrence_key == ^successor.recurrence_key and
          status == :running and id != ^successor.id
      )
      |> same_context(successor.execution_context)
      |> Ash.Query.sort(inserted_at: :asc, id: :asc)
      |> Ash.Query.lock(:for_update)
      |> Ash.read!(Scope.engine(scope))

    {superseded, left_running} =
      Enum.reduce(open, {[], []}, fn instance, {superseded, left} ->
        # Locks before writes, top down, as a cancel takes them (`AshBpmn.Runtime.CallTree`).
        descendants = CallTree.lock_descendants(resources, [instance], scope)

        if claimed?(resources, [instance | descendants], scope) do
          {superseded, [instance.id | left]}
        else
          supersede!(resources, instance, descendants, successor, scope)
          {[instance.id | superseded], left}
        end
      end)

    %{
      "key" => successor.recurrence_key,
      "superseded_instance_ids" => Enum.reverse(superseded),
      "left_running_instance_ids" => Enum.reverse(left_running)
    }
  end

  # `== nil` never matches in SQL, and a run with no context is a run (it is refused at its
  # first effect, but a process with no effects never needs one), so say it with `is_nil`.
  defp same_context(query, nil), do: Ash.Query.filter(query, is_nil(execution_context))

  defp same_context(query, context),
    do: Ash.Query.filter(query, execution_context == ^context)

  defp claimed?(resources, instances, scope) do
    ids = Enum.map(instances, & &1.id)

    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id in ^ids and status == :claimed)
    |> Ash.exists?(Scope.engine(scope))
  end

  defp supersede!(resources, instance, descendants, successor, scope) do
    data = %{"reason" => @reason, "superseded_by_instance_id" => successor.id}

    open_tasks =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id and status == :open)
      |> Ash.read!(Scope.engine(scope))

    :ok = AshBpmn.halt_instance_work(resources, instance, :instance_superseded, scope)
    _superseded = resources.instance.supersede!(instance, successor.id, Scope.engine(scope))

    CallTree.cancel(
      resources,
      descendants,
      %{
        "cancelled_by_id" => actor_id(scope.actor),
        "reason" => @reason,
        "cascaded_from_instance_id" => instance.id
      },
      scope
    )

    Enum.each(open_tasks, fn task ->
      resources.process_event.create!(
        %{
          instance_id: task.instance_id,
          token_id: task.token_id,
          node_id: task.node_id,
          task_id: task.id,
          kind: :task_cancelled,
          data: data
        },
        Scope.engine(scope)
      )
    end)

    resources.process_event.create!(
      %{instance_id: instance.id, kind: :instance_superseded, data: data},
      Scope.engine(scope)
    )

    :ok
  end

  defp actor_id(%{id: id}), do: id
  defp actor_id(_actor), do: nil
end
