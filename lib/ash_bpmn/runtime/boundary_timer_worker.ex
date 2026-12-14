# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.BoundaryTimerWorker do
  @moduledoc """
  Fires an interrupting timer boundary event: cancels the activity and routes out through the
  boundary's own flow.

  Job args: `%{"instance_id" => id, "token_id" => id, "boundary_id" => binary,
  "attached_to" => binary}`.

  ## The order of operations is the whole design

  The task is cancelled **before** the token is claimed, and reversing those two loses human
  decisions.

  `AshBpmn.complete_task/2` writes `human_task.complete!` first and claims the token
  afterwards, so there is a window in which the task row says `:completed` and carries a
  `decided_by_id` while its token is still `:waiting`. A boundary that claimed the token first
  would win that window: it would route down the escalation path while a real approval, made
  by a real person, sat in the database unacted upon. Cancelling the task first means the
  boundary loses that race instead -- `:cancel` will not apply to a completed task -- which is
  the right way round, because a decision that was actually made should beat a deadline.

  The interrupted task is **cancelled, never force-completed**. `outcome` is what reporting
  and post-task FEEL conditions read, so inventing one for a task nobody decided makes an
  undecided task indistinguishable from a decided one.

  ## Receive tasks and call activities

  A receive task has no task row: the claim on its parked token is the whole interruption, and
  it races the message's own claim, so exactly one of a late message and the deadline wins.

  An interrupted call activity stops its child, and the child's own children, in the same step
  (Camunda terminates the called instance the same way). The child rows are locked before the
  parent's token is claimed -- see `AshBpmn.Runtime.CallTree` for why that order is the one
  that cannot deadlock against a child finishing at the same moment. A non-interrupting
  boundary leaves the child running, as it leaves a user task open.
  """

  use Oban.Worker, max_attempts: 3

  require Ash.Query

  alias AshBpmn.Config
  alias AshBpmn.FlightView
  alias AshBpmn.Runtime.CallTree
  alias AshBpmn.Runtime.DomainResolver
  alias AshBpmn.Runtime.Step
  alias AshBpmn.Runtime.TimerLedger
  alias AshBpmn.Scope

  def queue, do: Config.queue()

  @impl true
  def perform(%Oban.Job{args: args}) do
    scope = Scope.from_job(args, :timer)
    resources = DomainResolver.resolve!(scope.domain)

    token =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^args["token_id"])
      |> Ash.read_one!(Scope.engine(scope))

    cond do
      is_nil(token) ->
        {:cancel, :token_gone}

      # A dead or consumed token has no branch to run beside. The interrupting path finds this
      # out at the claim; the non-interrupting path never claims, so it has to ask.
      token.status not in [:waiting, :executing, :active] ->
        {:ok, :not_live}

      # Its ledger row was cancelled (the activity ended, or the timer was rescheduled) and
      # this job escaped Oban's cancel.
      TimerLedger.cancelled?(resources, args, scope) ->
        {:ok, :skipped}

      true ->
        interrupt(resources, token, args, scope)
    end
  end

  # One step either way, under the instance's lock: what the boundary does to the attached
  # task, the token and the new branch commits together or not at all. An interrupt that
  # cancelled the task and died before routing used to leave a cancelled task on a token still
  # parked for it.
  defp interrupt(resources, token, args, scope) do
    resources
    |> Step.transaction(
      fn _locked ->
        cond do
          # Read again under the lock: a completion, cancel or reschedule that committed while
          # this firing waited for it cancelled the row, and wins (DESIGN.md §11.4).
          TimerLedger.cancelled?(resources, args, scope) ->
            {:ok, :skipped}

          args["interrupting"] == false ->
            spawn_branch(resources, token, args, scope)

          true ->
            do_interrupt(resources, token, args, scope)
        end
      end,
      lock: {token.instance_id, scope}
    )
    |> case do
      {:ok, result} -> result
      {:error, :lost_to_completion} -> {:ok, :lost_to_completion}
      {:error, :not_waiting} -> {:ok, :not_waiting}
      {:error, :instance_gone} -> {:cancel, :instance_gone}
      {:error, reason} -> {:error, reason}
    end
  end

  # Non-interrupting: the activity keeps running and a *second* branch starts at the boundary.
  #
  # Nothing is claimed and nothing is cancelled, which is what makes it non-interrupting --
  # the attached token stays exactly as it was, parked on its approval, and the new token is
  # an ordinary live branch beside it. The instance now waits for both, which it could not do
  # until completion moved from the first branch to the last.
  #
  # `parent_token_id` records where the branch came from. There is no join that reunites them
  # and BPMN does not expect one: a non-interrupting branch runs to its own end.
  #
  # A cycle's next repetition is armed in the same step, so a row already recorded fired means
  # a delivery of this job finished and a redelivery starts nothing.
  #
  # The token is read again under the lock: an activity that completed while this firing waited
  # consumed it, and a branch beside an activity that is over is not a branch beside anything.
  defp spawn_branch(resources, token, args, scope) do
    token =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^token.id)
      |> Ash.read_one!(Scope.engine(scope))

    cond do
      is_nil(token) or token.status not in [:waiting, :executing, :active] ->
        {:ok, :not_live}

      match?(%{status: :fired}, TimerLedger.own_row(resources, args, scope)) ->
        {:ok, :already_fired}

      true ->
        do_spawn_branch(resources, token, args, scope)
    end
  end

  defp do_spawn_branch(resources, token, args, scope) do
    boundary_id = args["boundary_id"]

    record_fired(resources, token, args, scope)

    if args["cycle"] do
      TimerLedger.arm_next(resources, {:boundary, token}, __MODULE__, args, scope)
    end

    resources.process_event.create!(
      record(resources, token, boundary_id, :activity_interrupted, %{
        "timer_kind" => "boundary",
        "interrupting" => false,
        "attached_to" => args["attached_to"]
      }),
      Scope.engine(scope)
    )

    new_token =
      resources.token.create!(
        %{
          instance_id: token.instance_id,
          node_id: boundary_id,
          status: :active,
          parent_token_id: token.id,
          routing: token.routing || %{}
        },
        Scope.engine(scope)
      )

    FlightView.token_moved(load_instance(resources, token.instance_id, scope), new_token)

    AshBpmn.Runtime.Oban.insert(
      AshBpmn.Runtime.AdvanceWorker,
      Scope.to_job_args(scope, %{
        "instance_id" => token.instance_id,
        "token_id" => new_token.id,
        "node_id" => boundary_id
      })
    )

    {:ok, :branch_started}
  end

  defp do_interrupt(resources, token, args, scope) do
    task = find_task(resources, token, args["attached_to"], scope)
    children = CallTree.lock_running(resources, [token.id], scope)

    with :ok <- cancel_task(resources, task, scope),
         {:ok, token} <- resources.token.claim_waiting(token, ordinary_loss(scope)) do
      FlightView.token_moved(load_instance(resources, token.instance_id, scope), token)

      CallTree.cancel(
        resources,
        children,
        %{"reason" => "boundary_event", "boundary_id" => args["boundary_id"]},
        scope
      )

      route(resources, token, task, args, scope)
    else
      # Both losses are ordinary. `:lost_to_completion` means somebody decided the task
      # between this job being promoted and this line running; `:not_waiting` means the
      # branch was already pruned by a terminate, a cancel, or a redelivery of this job.
      #
      # Rolled back rather than returned, because the task may already be cancelled by the
      # time the claim loses, and a cancelled task on a branch nobody routed is exactly the
      # half-step this transaction exists to prevent.
      {:error, :task_not_cancellable} -> Step.rollback(resources, :lost_to_completion)
      {:error, _} -> Step.rollback(resources, :not_waiting)
    end
  end

  # A lost race inside the step is an answer, not an error: it must not abort the transaction
  # the way a failed action otherwise does, so the `else` above decides what to undo.
  defp ordinary_loss(scope), do: Keyword.put(Scope.engine(scope), :rollback_on_error?, false)

  defp find_task(resources, token, attached_to, scope) do
    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(token_id == ^token.id and node_id == ^attached_to)
    |> Ash.read!(Scope.engine(scope))
    |> List.first()
  end

  # A boundary on a user task with no task row is not a shape the compiler allows, but a
  # definition published by an older version could produce one. Nothing to cancel is not a
  # reason to refuse to interrupt.
  defp cancel_task(_resources, nil, _scope), do: :ok

  defp cancel_task(resources, task, scope) do
    case resources.human_task.cancel(task, ordinary_loss(scope)) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :task_not_cancellable}
    end
  end

  defp route(resources, token, task, args, scope) do
    boundary_id = args["boundary_id"]

    # Every pending job the token owns, found through the meta index. The task's own timers
    # carry the task in their meta, not the token, and are cancelled with the task below.
    AshBpmn.Runtime.Oban.cancel_all(%{"token_id" => token.id})

    if task do
      record(resources, token, task.node_id, :task_cancelled, %{
        "reason" => "boundary_event",
        "boundary_id" => boundary_id
      })
      |> then(&resources.process_event.create!(&1, Scope.engine(scope)))
    end

    record_fired(resources, token, args, scope)

    # The interrupted task's own timers (reminders, escalations, its expiry) end with it, in
    # Oban and in the ledger. Left `:scheduled`, the ledger would say they were still armed and
    # `reschedule_timers/2` would re-arm them for a cancelled task.
    if task do
      AshBpmn.cancel_task_timers(resources, task, :task_cancelled, scope, boundaries: false)
    end

    # The activity is over, so every other boundary timer it armed is too.
    TimerLedger.cancel_rows(
      resources,
      [token_id: token.id, kind: :boundary],
      :token_consumed,
      scope
    )

    resources.process_event.create!(
      record(resources, token, boundary_id, :activity_interrupted, %{
        "timer_kind" => "boundary",
        "interrupted" => args["attached_to"]
      }),
      Scope.engine(scope)
    )

    consumed = resources.token.consume!(token, Scope.engine(scope))

    new_token =
      resources.token.create!(
        %{
          instance_id: token.instance_id,
          node_id: boundary_id,
          status: :active,
          parent_token_id: token.id,
          routing: token.routing || %{}
        },
        Scope.engine(scope)
      )

    instance = load_instance(resources, token.instance_id, scope)
    FlightView.token_moved(instance, consumed)
    FlightView.token_moved(instance, new_token)

    AshBpmn.Runtime.Oban.insert(
      AshBpmn.Runtime.AdvanceWorker,
      Scope.to_job_args(scope, %{
        "instance_id" => token.instance_id,
        "token_id" => new_token.id,
        "node_id" => boundary_id
      })
    )

    {:ok, :interrupted}
  end

  # The interrupt path works from the token, which carries only `instance_id` — but the
  # broadcast payload names the definition and the subject, so the instance is read once per
  # site that needs it. These are deadline paths, not hot paths.
  defp load_instance(resources, instance_id, scope) do
    resources.instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^instance_id)
    |> Ash.read_one!(Scope.engine(scope))
  end

  # The firing, as every timer records one (DESIGN.md §11.4), with the key a host deduplicates
  # on. Written only on the path that won, so a boundary that lost to a completion fired nothing.
  defp record_fired(resources, token, args, scope) do
    TimerLedger.record_fired(resources, TimerLedger.own_row(resources, args, scope), scope)

    resources.process_event.create!(
      record(
        resources,
        token,
        args["boundary_id"],
        :timer_fired,
        Map.merge(AshBpmn.Runtime.TimerWorker.firing_data(args), %{
          "timer_kind" => "boundary",
          "attached_to" => args["attached_to"]
        })
      ),
      Scope.engine(scope)
    )
  end

  defp record(_resources, token, node_id, kind, data) do
    %{
      instance_id: token.instance_id,
      token_id: token.id,
      node_id: node_id,
      kind: kind,
      data: data
    }
  end
end
