# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.MultiInstance do
  @moduledoc false

  # The end of a multi-instance activity: what follows it runs once, after its last element.
  #
  # An activity that does its work in one step ends there, and one that waits ends where it is
  # woken: a person completes the task, the task expires, or the child process ends. All of them
  # ask here, so there is one answer to "was that the last one?".
  #
  # Two elements can finish at the same moment, and each would see the other's token as still
  # standing. Both therefore lock the token that fanned out, the parent of every element's,
  # before either counts. A child process that ends holds its own instance and not its parent's,
  # so the parent's instance cannot be that lock: taking it there would deadlock against a
  # cancel coming down the tree (see `CallTree`). Nor can the elements' own tokens: a step of
  # the parent holds its instance and then asks for one of those, while a child that ends in an
  # error holds them and then asks for the instance. The token that fanned out is consumed, and
  # nothing else asks for it.

  require Ash.Query

  alias AshBpmn.{FlightView, Scope}
  alias AshBpmn.Runtime.{AdvanceWorker, Reenqueue}
  alias AshBpmn.Runtime.Oban, as: BpmnOban

  # Whether the token runs an activity for one element, rather than having just arrived at it.
  defp element?(graph, token) do
    as = element_key(graph, token.node_id)
    is_binary(as) and not is_nil(token.fork_id) and Map.has_key?(token.routing || %{}, as)
  end

  defp element_key(graph, node_id), do: get_in(graph, ["nodes", node_id, "multi_instance", "as"])

  # Held to the end of the step. A child process that ends takes it before it wakes its
  # element's token.
  @doc false
  @spec lock(map(), map(), Scope.t()) :: :ok
  def lock(resources, %{fork_id: fork_id, parent_token_id: fanned_out}, scope)
      when not is_nil(fork_id) and not is_nil(fanned_out) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^fanned_out)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one!(Scope.engine(scope))

    :ok
  end

  def lock(_resources, _token, _scope), do: :ok

  defp elements(resources, token, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      instance_id == ^token.instance_id and fork_id == ^token.fork_id and
        node_id == ^token.node_id
    )
    |> Ash.read!(Scope.engine(scope))
  end

  # Where an activity that ended for this token leaves it: `:single` when it is no element,
  # `{:waiting, n}` when `n` other elements are not done, and `:last`.
  #
  # A dead token is not done: the engine gave up on that element, `AshBpmn.retry_instance/2`
  # brings it back, and the activity is not over before.
  @doc false
  @spec finished(map(), map(), map(), Scope.t()) :: :single | {:waiting, pos_integer()} | :last
  def finished(resources, graph, token, scope) do
    if element?(graph, token) do
      lock(resources, token, scope)

      resources
      |> elements(token, scope)
      |> Enum.count(&(&1.id != token.id and &1.status != :consumed))
      |> case do
        0 -> :last
        remaining -> {:waiting, remaining}
      end
    else
      :single
    end
  end

  # The two things that can follow an element whose token has been consumed. This one when
  # others are still to come.
  @doc false
  @spec wait_for_rest(map(), map(), pos_integer(), Scope.t()) :: :ok
  def wait_for_rest(resources, token, remaining, scope) do
    record!(
      resources,
      token,
      :branch_completed,
      %{"multi_instance" => "instance", "instances_remaining" => remaining},
      scope
    )
  end

  # And this one after the last: the token the fan-out was holding back, at each of `node_ids`.
  #
  # Routing comes from the *joining* token, minus the element key -- which is deliberate. Each
  # instance ran for one element and carrying any single one of them past the join would make
  # the continuation look like it belonged to whichever branch happened to finish last. It names
  # no parent for the same reason.
  @doc false
  @spec carry_on(map(), map(), map(), map(), [String.t()], Scope.t(), map()) :: :ok
  def carry_on(resources, graph, instance, token, node_ids, scope, job_args \\ %{}) do
    record!(resources, token, :node_completed, %{"multi_instance" => "joined"}, scope)
    routing = Map.delete(token.routing || %{}, element_key(graph, token.node_id))

    Enum.each(node_ids, fn node_id ->
      new_token =
        resources.token.create!(
          %{instance_id: instance.id, node_id: node_id, status: :active, routing: routing},
          Scope.engine(scope)
        )

      FlightView.token_moved(instance, new_token)

      args = %{
        "instance_id" => instance.id,
        "token_id" => new_token.id,
        "node_id" => node_id
      }

      BpmnOban.insert(AdvanceWorker, Scope.to_job_args(scope, Map.merge(args, job_args)))
    end)
  end

  # What was decided for each element of a multi-instance user task, by the latest decision on
  # each: `%{own: …, onward: …, all: …}`.
  #
  # `own` is what the task's own flows read as `task.outcome`, and `onward` what the next node
  # reads: the outcome every element shares, or nil when they differ. Taking the last one given
  # would let whoever answers last decide for everybody. `all` are the distinct outcomes, for
  # saying so. An expiry passes nothing onward, as it passes nothing on from a single task.
  @doc false
  @spec outcomes(map(), map(), Scope.t()) :: %{
          own: String.t() | nil,
          onward: String.t() | nil,
          all: [String.t()]
        }
  def outcomes(resources, token, scope) do
    token_ids = resources |> elements(token, scope) |> Enum.map(& &1.id)

    decided =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(token_id in ^token_ids and status == :completed)
      |> Ash.Query.sort(updated_at: :asc, id: :asc)
      |> Ash.read!(Scope.engine(scope))
      |> Map.new(&{&1.token_id, &1})
      |> Map.values()

    all = decided |> Enum.map(&to_string(&1.outcome)) |> Enum.uniq() |> Enum.sort()

    %{
      own: shared(all),
      onward: decided |> Enum.map(&Reenqueue.outcome_of/1) |> shared(),
      all: all
    }
  end

  defp shared(outcomes) do
    case Enum.uniq(outcomes) do
      [one] -> one
      _ -> nil
    end
  end

  defp record!(resources, token, kind, data, scope) do
    resources.process_event.create!(
      %{
        instance_id: token.instance_id,
        token_id: token.id,
        node_id: token.node_id,
        kind: kind,
        data: data
      },
      Scope.engine(scope)
    )

    :ok
  end
end
