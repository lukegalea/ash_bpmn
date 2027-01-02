# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.TimerWorker do
  @moduledoc """
  Oban worker that fires task timers (remind, escalate, expire).

  Job args: `%{"task_id" => id, "kind" => "remind" | "escalate" | "expire", "index" => n}`,
  and `"signal"` on an escalation that throws one.

  - `remind` -- records `:timer_fired` and delivers a `:remind` notice.
  - `escalate` -- with `signal`, throws it. Otherwise asks the resolver's `escalate/2` whom to
    add, writes them as candidates minus the task's exclusions (DESIGN.md §11.6), and
    delivers an `:escalated` notice.
  - `expire` -- force-completes the task with outcome `:expired`, routes the token, and
    delivers an `:expired` notice when a notifier is configured.

  Every firing has a key, `"<task id>/<node id>/<timer index>/<repetition>"`, the same on
  every retry. Notices go through `AshBpmn.Runtime.Notices` after the firing's writes have
  committed; a delivery that fails returns `{:error, _}` so Oban retries the job, and the
  retry finds its writes already made under the same key and adds none.
  """

  use Oban.Worker, max_attempts: 3

  require Ash.Query

  alias AshBpmn.Config
  alias AshBpmn.FlightView
  alias AshBpmn.Runtime.DomainResolver
  alias AshBpmn.Runtime.GiveUp
  alias AshBpmn.Runtime.MultiInstance
  alias AshBpmn.Runtime.Notices
  alias AshBpmn.Runtime.Routing
  alias AshBpmn.Runtime.Step
  alias AshBpmn.Runtime.TimerLedger
  alias AshBpmn.Scope

  def queue, do: Config.queue()

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    task_id = args["task_id"]
    kind = args["kind"]

    scope = Scope.from_job(args, :timer)
    resources = DomainResolver.resolve!(scope.domain)

    task =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^task_id)
      |> Ash.read_one!(Scope.engine(scope))

    cond do
      is_nil(task) ->
        {:ok, :skipped}

      # Nothing fires for work that is over (DESIGN.md §11.4) -- except the retry of an expiry
      # whose own completion is what ended the task, and whose notice has not gone yet.
      task.status in [:completed, :cancelled] and kind == "expire" ->
        resume_expired_notice(resources, task, scope, job)

      task.status in [:completed, :cancelled] ->
        {:ok, :skipped}

      # A start deadline that escaped the claim's cancel (it was already running). The claim
      # recorded the ledger row's end; this firing is the one that must not happen.
      args["until"] == "claimed" and task.status != :open ->
        {:ok, :skipped}

      # A firing whose ledger row was cancelled (rescheduled, claimed, ended with its task)
      # escaped Oban's cancel; the row is the record that it must not fire.
      TimerLedger.cancelled?(resources, args, scope) ->
        {:ok, :skipped}

      true ->
        fire_timer(resources, task, kind, scope, job)
    end
  end

  # What every firing's event carries beside its kind: the stable key a host deduplicates on
  # (DESIGN.md §11.4), the repetition, the instant it was due and whether it was already past
  # when armed. Absent from jobs armed before §11, which carry none of it.
  @doc false
  def firing_data(args) do
    args
    |> Map.take(["key", "repetition", "due_at", "late", "timer_job_id"])
  end

  # ── remind ────────────────────────────────────────────────────────────────

  # A reminder's writes are one step: its event, its ledger row and, for a cycle, the next
  # repetition commit together, so a redelivery that finds them written adds nothing (no
  # second next repetition). The notice goes after the step commits; a retry whose delivery
  # failed finds the writes made and only delivers, under the same key.
  defp fire_timer(resources, task, "remind", scope, job) do
    timer = timer_info(resources, task, job.args, scope)
    fun = fn -> remind(resources, task.id, timer, scope, job.args) end

    task
    |> locked_step(resources, scope, fun)
    |> case do
      {:ok, {:reminded, task}} ->
        deliver_remind(resources, task, timer, scope, job, :reminded)

      {:ok, {:already_fired, task}} ->
        deliver_remind(resources, task, timer, scope, job, :already_fired)

      {:ok, :over} ->
        {:ok, :skipped}

      {:error, :instance_gone} ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── escalate ──────────────────────────────────────────────────────────────

  # An escalation that names a signal throws it instead of calling the resolver.
  #
  # That is the difference between notifying somebody and starting something: a resolver's
  # `escalate/2` reaches a person through whatever the host wired up, and a signal reaches
  # every process listening for that name. A modeller who wants the second should not have to
  # ask an Elixir developer for it.
  #
  # The throw is one step with its `:timer_fired` and its ledger row, under the instance's
  # lock, so a redelivered firing finds them written and throws nothing: one escalation starts
  # what it starts once. A throw that fails writes nothing in the step; `:escalation_failed` is
  # recorded and Oban retries, and only the final attempt closes the ledger row.
  defp fire_timer(
         resources,
         task,
         "escalate",
         scope,
         %Oban.Job{args: %{"signal" => name} = args} = job
       )
       when is_binary(name) and name != "" do
    timer = timer_info(resources, task, args, scope)
    fun = fn -> throw_signal(resources, task.id, name, timer, scope, args) end

    task
    |> locked_step(resources, scope, fun)
    |> case do
      {:ok, :escalated} ->
        {:ok, :escalated}

      {:ok, :already_fired} ->
        {:ok, :already_fired}

      {:ok, :over} ->
        {:ok, :skipped}

      {:ok, {:failed, reason}} ->
        record_task_event(
          resources,
          task,
          :escalation_failed,
          scope,
          Map.merge(firing_data(args), %{
            "timer_kind" => "escalate",
            "key" => timer.key,
            "error" => inspect(reason)
          })
        )

        if final_attempt?(job), do: record_fire(resources, task, :escalate, scope, args)
        {:error, inspect(reason)}

      {:error, :instance_gone} ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Escalation adds people; the engine keeps the exclusions (DESIGN.md §11.6). The resolver
  # answers whom to add, `{:ok, [principal]}`. The engine subtracts the task's exclusions,
  # writes the rest as candidate rows in the task's tenant, never removes a candidate or the
  # assignee, records `:task_escalated`, and only then -- after that commits -- hands the
  # notice to the notifier, so a failed delivery never undoes the escalation.
  #
  # An answer that is empty, or that the exclusions empty, reached nobody: recorded as
  # `:escalation_reached_nobody` and not retried, because the same organization gives the same
  # answer. An error, a raise or any other shape (a bare `:ok` from the old contract included)
  # is `:escalation_failed` and returned, so Oban retries.
  #
  # A host with no `escalate/2` (possible only for a definition published before the
  # publish-time check) reaches nobody too, and says so, rather than recording a firing that
  # told no one.
  defp fire_timer(resources, task, "escalate", scope, job) do
    resolver = Config.assignment_resolver!()
    timer = timer_info(resources, task, job.args, scope)

    if Code.ensure_loaded?(resolver) and function_exported?(resolver, :escalate, 2) do
      with {:ok, ctx} <- escalation_ctx(resources, task, scope, timer),
           {:ok, principals} <- invoke_escalation(resolver, task, ctx) do
        escalated(resources, task, principals, timer, scope, job, ctx)
      else
        {:failed, message} ->
          record_task_event(resources, task, :escalation_failed, scope, %{
            "timer_kind" => "escalate",
            "key" => timer.key,
            "error" => message
          })

          {:error, message}
      end
    else
      record_reached_nobody(resources, task, timer, scope, job.args, %{
        "reason" => "no_escalate_callback"
      })

      {:ok, :no_escalation_handler}
    end
  end

  # ── expire ────────────────────────────────────────────────────────────────

  # The expiry is one step, under the instance's lock: the forced completion, its events, the
  # wake and the token's next move commit together. An expiry that died after forcing the
  # task complete used to leave an `:expired` task on a token still parked for it.
  #
  # The notice goes after the step commits. Expiry routes the graph whether or not anyone is
  # told, so a notifier that fails retries the job, and the retry finds the task already
  # expired and only delivers (`resume_expired_notice/4`).
  #
  # A step that fails, as when a condition on the task's flows cannot be evaluated, leaves the
  # task open and is asked again: what stopped it may pass. Only the last attempt gives up
  # (`expire_unrouted/6`).
  defp fire_timer(resources, task, "expire", scope, job) do
    fun = fn ->
      case current(resources, task.id, job.args, scope) do
        :over -> {:ok, :skipped}
        {:ok, task} -> expire(resources, task, scope, job)
      end
    end

    case expiry_step(task, resources, scope, fun) do
      {:ok, {:ok, :expired}} -> deliver_expired(resources, task, scope, job)
      {:ok, result} -> result
      {:error, :instance_gone} -> {:ok, :skipped}
      failure -> expiry_failed(resources, task, failure, scope, job)
    end
  end

  defp fire_timer(_resources, _task, kind, _scope, _job) do
    {:error, "unknown timer kind: #{kind}"}
  end

  defp expiry_step(task, resources, scope, fun) do
    locked_step(task, resources, scope, fun)
  rescue
    e -> {:raised, e, __STACKTRACE__}
  end

  # A standalone approval has no token to route and no instance to fail: its expiry is only the
  # engine's own writes.
  defp expiry_failed(resources, task, failure, scope, job) do
    cond do
      final_attempt?(job) and not is_nil(task.token_id) ->
        expire_unrouted(resources, task, failure_message(failure), scope, job)

      match?({:raised, _, _}, failure) ->
        {:raised, e, stacktrace} = failure
        reraise e, stacktrace

      true ->
        failure
    end
  end

  defp failure_message({:raised, e, _stacktrace}), do: Exception.message(e)
  defp failure_message({:error, reason}), do: inspect(reason)

  # The last attempt of an expiry that could not be routed. The deadline has passed whatever the
  # diagram says next, so the expiry stands, and the instance fails at the task with the error,
  # as it does at any other node the engine runs out of attempts on. Left open, the task would
  # wait past its deadline with no timer to end it, and nothing would ask again:
  # `AshBpmn.retry_instance/2` takes up a failed instance, and no call re-arms a spent timer.
  defp expire_unrouted(resources, task, error, scope, job) do
    fun = fn ->
      case current(resources, task.id, job.args, scope) do
        :over ->
          {:ok, :skipped}

        {:ok, task} ->
          record_expiry(resources, task, scope, job)
          give_up(resources, task, error, scope, job)
          {:ok, :expired}
      end
    end

    case locked_step(task, resources, scope, fun) do
      {:ok, {:ok, :expired}} -> deliver_expired(resources, task, scope, job)
      {:ok, result} -> result
      {:error, :instance_gone} -> {:ok, :skipped}
      {:error, reason} -> {:error, reason}
    end
  end

  defp give_up(resources, task, error, scope, job) do
    token = Ash.get!(resources.token, task.token_id, Scope.engine(scope))

    # Losing the token is ordinary, as it is when the expiry routes.
    case resources.token.claim_waiting(
           token,
           Keyword.put(Scope.engine(scope), :rollback_on_error?, false)
         ) do
      {:ok, token} ->
        GiveUp.write!(resources, load_instance(resources, task, scope), token, error, scope, %{
          "attempts" => job.attempt,
          "timer_kind" => "expire",
          "key" => timer_info(resources, task, job.args, scope).key
        })

      {:error, _} ->
        :ok
    end
  end

  defp throw_signal(resources, task_id, name, timer, scope, args) do
    with {:ok, task} <- current(resources, task_id, args, scope),
         false <- fired_under_key?(resources, task, timer, args, scope) do
      case AshBpmn.emit_signal(name,
             instance: load_instance(resources, task, scope),
             node_id: task.node_id,
             payload: %{"task_id" => task.id, "escalated" => true},
             actor: Map.get(scope, :actor),
             tenant: Map.get(scope, :tenant)
           ) do
        {:ok, _signal} ->
          record_task_event(
            resources,
            task,
            :timer_fired,
            scope,
            Map.merge(firing_data(args), %{
              "timer_kind" => "escalate",
              "handler" => "signal",
              "signal_name" => name,
              "key" => timer.key
            })
          )

          record_fire(resources, task, :escalate, scope, args)
          :escalated

        {:error, reason} ->
          {:failed, reason}
      end
    else
      :over -> :over
      true -> :already_fired
    end
  end

  # This firing already happened: its ledger row says fired, or its key has a `:timer_fired`.
  defp fired_under_key?(resources, task, timer, args, scope) do
    match?(%{status: :fired}, TimerLedger.own_row(resources, args, scope)) or
      fired?(resources, task, timer.key, scope)
  end

  defp final_attempt?(%Oban.Job{attempt: attempt, max_attempts: max})
       when is_integer(attempt) and is_integer(max),
       do: attempt >= max

  defp final_attempt?(_job), do: false

  # A firing's writes run as one step under the instance's lock, the lock a completion, a
  # cancel, a claim and `reschedule_timers/2` also take. A standalone approval has no instance,
  # and its step takes only the host's own lock, if it has one.
  defp locked_step(%{instance_id: nil}, resources, scope, fun),
    do: Step.transaction(resources, fun, lock: {nil, scope})

  defp locked_step(%{instance_id: id}, resources, scope, fun),
    do: Step.transaction(resources, fn _locked -> fun.() end, lock: {id, scope})

  # Inside the step, under the instance's lock (DESIGN.md §11.4). What `perform/1` read before
  # taking the lock is only a quick way out: a completion, cancel, claim or reschedule that
  # committed while this firing waited for the lock is seen here, and wins. Nothing fires for a
  # task that is over, a start deadline whose task was claimed, or a timer whose ledger row was
  # cancelled.
  defp current(resources, task_id, args, scope) do
    task =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^task_id)
      |> Ash.read_one!(Scope.engine(scope))

    cond do
      is_nil(task) or task.status in [:completed, :cancelled] -> :over
      args["until"] == "claimed" and task.status != :open -> :over
      TimerLedger.cancelled?(resources, args, scope) -> :over
      true -> {:ok, task}
    end
  end

  defp remind(resources, task_id, timer, scope, args) do
    case current(resources, task_id, args, scope) do
      :over ->
        :over

      {:ok, task} ->
        if fired_under_key?(resources, task, timer, args, scope) do
          {:already_fired, task}
        else
          {fire_remind(resources, task, timer, scope, args), task}
        end
    end
  end

  defp fire_remind(resources, task, timer, scope, args) do
    resources.process_event.create!(
      %{
        instance_id: task.instance_id,
        token_id: task.token_id,
        node_id: task.node_id,
        task_id: task.id,
        kind: :timer_fired,
        data: Map.merge(firing_data(args), %{"timer_kind" => "remind", "key" => timer.key})
      },
      Scope.engine(scope)
    )

    record_fire(resources, task, :remind, scope, args)
    arm_next_repetition(resources, task, scope, args)
    :reminded
  end

  # A redelivery of a firing whose writes and notice both happened does nothing. One whose
  # delivery failed delivers again, under the same key; with no notifier, the first delivery
  # already recorded `:notice_undelivered`, and a redelivery does not record it twice.
  defp deliver_remind(resources, task, timer, scope, job, result) do
    if result == :already_fired and
         (is_nil(Config.task_notifier()) or
            Notices.settled?(resources, task, timer.key, scope)) do
      {:ok, :already_fired}
    else
      case Notices.deliver(resources, task, :remind, timer, [], scope, job, notice_opts(job)) do
        :ok -> {:ok, :reminded}
        {:error, message} -> {:error, message}
      end
    end
  end

  # One repetition is armed at a time, by the firing of the one before (DESIGN.md §11.3). The
  # new job joins the task's timer ids, so completing the task cancels it like the rest.
  defp arm_next_repetition(resources, task, scope, %{"cycle" => _} = args) do
    case TimerLedger.arm_next(resources, {:task, task}, __MODULE__, args, scope) do
      nil ->
        :ok

      job_id ->
        task = reload_task(resources, task, scope)

        resources.human_task.attach_timers!(
          task,
          Enum.uniq((task.timer_job_ids || []) ++ [job_id]),
          Scope.engine(scope)
        )
    end
  end

  defp arm_next_repetition(_resources, _task, _scope, _args), do: :ok

  defp reload_task(resources, task, scope) do
    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^task.id)
    |> Ash.read_one!(Scope.engine(scope))
  end

  # `task` is the row as it was before it expired: the assignee it had is who is told.
  defp deliver_expired(resources, task, scope, job) do
    timer = timer_info(resources, task, job.args, scope)

    case Notices.deliver(resources, task, :expired, timer, [], scope, job, notice_opts(job)) do
      :ok -> {:ok, :expired}
      {:error, message} -> {:error, message}
    end
  end

  defp resume_expired_notice(resources, task, scope, job) do
    timer = timer_info(resources, task, job.args, scope)

    if task.outcome == "expired" and not is_nil(Config.task_notifier()) and
         expired_by_timer?(resources, task, scope) and
         not Notices.settled?(resources, task, timer.key, scope) do
      deliver_expired(resources, task, scope, job)
    else
      {:ok, :skipped}
    end
  end

  defp expired_by_timer?(resources, task, scope) do
    resources.process_event
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(task_id == ^task.id and kind == :task_expired)
    |> Ash.read!(Scope.engine(scope))
    |> Enum.any?()
  end

  # Everything an expiry writes but the token's next move.
  defp record_expiry(resources, task, scope, %Oban.Job{args: args} = job) do
    # Force complete the task with :expired outcome
    resources.human_task.force_complete!(task, :expired, Scope.engine(scope))

    # Record the expiration event
    resources.process_event.create!(
      %{
        instance_id: task.instance_id,
        token_id: task.token_id,
        node_id: task.node_id,
        task_id: task.id,
        kind: :task_expired,
        data: firing_data(args)
      },
      Scope.engine(scope)
    )

    # And the firing itself, so a reader counting `:timer_fired` keys sees every timer that
    # fired, the expiry included (DESIGN.md §11.4).
    resources.process_event.create!(
      %{
        instance_id: task.instance_id,
        token_id: task.token_id,
        node_id: task.node_id,
        task_id: task.id,
        kind: :timer_fired,
        data: Map.merge(firing_data(args), %{"timer_kind" => "expire"})
      },
      Scope.engine(scope)
    )

    record_fire(resources, task, :expire, scope, args)

    # The task is over, so its other timers are: reminders, escalations and the activity's
    # boundary timers stop here, in Oban and in the ledger, with reason `:task_expired`. Left
    # `:scheduled`, the ledger would say they were still armed, and `reschedule_timers/2` would
    # re-arm a reminder for a task nobody can act on. This job is the one running, and is left
    # alone.
    own = TimerLedger.own_row(resources, args, scope)
    running = Enum.reject([job.id, own && own.oban_job_id], &is_nil/1)
    AshBpmn.cancel_task_timers(resources, task, :task_expired, scope, except: running)
  end

  defp expire(resources, task, scope, job) do
    record_expiry(resources, task, scope, job)

    # If this is a process task (has token_id), advance the token
    if task.token_id do
      token =
        resources.token
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(id == ^task.token_id)
        |> Ash.read_one!(Scope.engine(scope))

      # Same wake-as-guard as the completion path: a timer firing on a task someone has just
      # completed must lose, and a status read cannot arbitrate that.
      case resources.token.claim_waiting(
             token,
             # Losing is ordinary here; it must not roll the expiry back with it.
             Keyword.put(Scope.engine(scope), :rollback_on_error?, false)
           ) do
        {:error, _} ->
          :ok

        {:ok, token} ->
          if task.instance_id do
            instance =
              resources.instance
              |> Ash.Query.for_read(:read)
              |> Ash.Query.filter(id == ^task.instance_id)
              |> Ash.read_one!(Scope.engine(scope))

            FlightView.token_moved(instance, token)

            definition =
              AshBpmn.DefinitionLoader.load!(
                resources.definition,
                instance.definition_id,
                instance,
                scope
              )

            graph = definition.graph

            case MultiInstance.finished(resources, graph, token, scope) do
              {:waiting, remaining} ->
                consume!(resources, instance, token, scope)
                MultiInstance.wait_for_rest(resources, token, remaining, scope)

              arrival ->
                leave_expired(resources, graph, instance, token, task, arrival, scope)
            end
          end
      end
    end

    {:ok, :expired}
  end

  # Expiry evaluates its conditions like any other transition out of the node.
  #
  # It used to take the first outgoing flow, on the reasoning that a timeout has no
  # outcome to route on. That was wrong twice over: `force_complete` writes
  # `outcome: :expired` onto the task, so `task.outcome = "expired"` is exactly the
  # condition a modeller writes for this; and taking "the first flow" out of a node
  # with two of them is the engine choosing a branch the diagram did not.
  #
  # `fallback: :single_unconditioned` is the same fallback the completion path uses,
  # so a task with one plain outgoing flow still expires down it without needing a
  # condition written for a case with only one answer.
  #
  # The last element of a multi-instance task to end goes on with what all of them came to,
  # whether it was this expiry or a person that ended it.
  defp leave_expired(resources, graph, instance, token, task, arrival, scope) do
    decided =
      if arrival == :last,
        do: MultiInstance.outcomes(resources, token, scope),
        else: %{own: "expired", all: ["expired"]}

    expr_ctx = %{
      "task" => %{"outcome" => decided.own},
      "subject" =>
        AshBpmn.Feel.to_feel_value(
          AshBpmn.Subject.load(
            instance,
            scope,
            get_in(graph, ["nodes", task.node_id, "load"]) || []
          )
        ),
      "routing" => AshBpmn.Feel.to_feel_value(token.routing || %{})
    }

    case Routing.choose(graph, task.node_id, expr_ctx, fallback: :single_unconditioned) do
      # An expression that cannot answer is not survivable by guessing: raising sends the job
      # back to Oban, which is the same treatment the completion path gives it. A gateway that
      # silently picks a branch because a condition errored is the bug `Routing` was extracted
      # to end, and it would be no less a bug for happening on a timeout.
      {:error, reason} ->
        raise "routing from #{task.node_id} on expiry failed: #{reason}"

      # A completion refuses here: the person who asked is told, and the task stays open.
      # Nobody asked for an expiry, and the task is over, so the instance fails at the task, as
      # it does at any other node the diagram gives no way out of.
      {:ok, %{flow: nil, nulls: nulls}} ->
        GiveUp.write!(
          resources,
          instance,
          token,
          "no outgoing flow selected from #{task.node_id} after the task expired" <>
            Routing.null_summary(nulls) <> differing(decided.all),
          scope,
          %{"reason" => "no_flow_selected"}
        )

      {:ok, %{flow: flow}} when arrival == :last ->
        consume!(resources, instance, token, scope)

        MultiInstance.carry_on(resources, graph, instance, token, [flow["to"]], scope, %{
          "task_outcome" => decided.onward
        })

      {:ok, %{flow: flow}} ->
        consume!(resources, instance, token, scope)
        follow(resources, instance, token, flow["to"], scope)
    end
  end

  defp differing([_one]), do: ""
  defp differing(outcomes), do: "; its elements ended differently: #{Enum.join(outcomes, ", ")}"

  defp consume!(resources, instance, token, scope) do
    consumed = resources.token.consume!(token, Scope.engine(scope))
    FlightView.token_moved(instance, consumed)
  end

  defp follow(resources, instance, token, node_id, scope) do
    new_token =
      resources.token.create!(
        %{
          instance_id: instance.id,
          node_id: node_id,
          status: :active,
          parent_token_id: token.id,
          # As past a completed task: a value promoted before the task is read after it,
          # however the task ended.
          routing: token.routing || %{}
        },
        Scope.engine(scope)
      )

    FlightView.token_moved(instance, new_token)

    AshBpmn.Runtime.Oban.insert(
      AshBpmn.Runtime.AdvanceWorker,
      Scope.to_job_args(scope, %{
        "instance_id" => instance.id,
        "token_id" => new_token.id,
        "node_id" => node_id,
        # What the next node reads as `task.outcome`, as past a completed task.
        "task_outcome" => "expired"
      })
    )
  end

  # ── escalation, the engine's half ─────────────────────────────────────────

  defp escalated(resources, task, principals, timer, scope, job, ctx) do
    fun = fn -> escalate_step(resources, task.id, principals, timer, scope, job.args) end

    task
    |> locked_step(resources, scope, fun)
    |> case do
      {:ok, {:added, current, added}} ->
        opts = Keyword.put(notice_opts(job), :instance, ctx.instance)

        if Notices.settled?(resources, current, timer.key, scope) do
          {:ok, :escalated}
        else
          case Notices.deliver(resources, current, :escalated, timer, added, scope, job, opts) do
            :ok -> {:ok, :escalated}
            {:error, message} -> {:error, message}
          end
        end

      {:ok, :reached_nobody} ->
        {:ok, :escalation_reached_nobody}

      {:ok, :over} ->
        {:ok, :skipped}

      {:error, :instance_gone} ->
        {:ok, :skipped}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Inside the step. The task is re-read: a completion or cancel that won meanwhile ends the
  # escalation with nothing written. A retry of the same key finds its `:task_escalated` (or
  # `:escalation_reached_nobody`) already written and reuses it, so a replayed firing adds one
  # set of rows, not two.
  #
  # The task's row is locked first. A standalone task has no instance whose lock would put two
  # escalations of it one after the other, and each would then write a candidate's bases from
  # a read that lacks the other's.
  defp escalate_step(resources, task_id, principals, timer, scope, args) do
    lock_task(resources, task_id, scope)

    case current(resources, task_id, args, scope) do
      :over -> :over
      {:ok, task} -> escalate_current(resources, task, principals, timer, scope, args)
    end
  end

  defp lock_task(resources, task_id, scope) do
    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^task_id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one!(Scope.engine(scope))
  end

  defp escalate_current(resources, task, principals, timer, scope, args) do
    cond do
      previous = keyed_event(resources, task, :task_escalated, timer.key, scope) ->
        {:added, task, Enum.map(previous.data["added"] || [], &principal_from_data/1)}

      keyed_event(resources, task, :escalation_reached_nobody, timer.key, scope) ->
        :reached_nobody

      true ->
        add_candidates(resources, task, principals, timer, scope, args)
    end
  end

  defp add_candidates(resources, task, principals, timer, scope, args) do
    excluded = task.excluded_principal_ids || []
    rows = AshBpmn.AssignmentResolver.candidate_rows(principals)
    requested = Enum.map(rows, &%{type: &1.principal_type, id: &1.principal_id})
    {refused, remaining} = Enum.split_with(requested, &(&1.id in excluded))

    if remaining == [] do
      record_reached_nobody(resources, task, timer, scope, args, %{
        "requested" => length(requested),
        "refused" => Enum.map(refused, & &1.id)
      })

      :reached_nobody
    else
      existing = candidate_rows(resources, task, scope)
      added = Enum.reject(remaining, &is_map_key(existing, &1))

      # In the task's tenant, whatever the job carried: a candidate row in another tenant
      # would be a person who cannot see the task they were given.
      tenant_scope = %{scope | tenant: Map.get(task, :organization_id) || scope.tenant}

      rows
      |> Enum.filter(&(%{type: &1.principal_type, id: &1.principal_id} in added))
      |> Enum.each(fn attrs ->
        resources.task_candidate.create!(
          Map.put(attrs, :task_id, task.id),
          Scope.engine(tenant_scope)
        )
      end)

      renamed = add_bases(resources, rows, remaining, existing, tenant_scope)

      # On a claimed task the people added cannot act until the holder delegates to one of
      # them: escalation never takes a task from whoever holds it (DESIGN.md §11.6). The event
      # names the holder, so a reader does not take the escalation for a transfer.
      record_task_event(resources, task, :task_escalated, scope, %{
        "key" => timer.key,
        "repetition" => timer.repetition,
        "held_by" => held_by(task),
        "added" => Enum.map(added, &principal_data/1),
        "already_candidates" => Enum.map(remaining -- added, & &1.id),
        "basis_added" => renamed,
        "refused" => Enum.map(refused, & &1.id)
      })

      record_task_event(
        resources,
        task,
        :timer_fired,
        scope,
        Map.merge(firing_data(args), %{
          "timer_kind" => "escalate",
          "handler" => "resolver",
          "key" => timer.key
        })
      )

      record_fire(resources, task, :escalate, scope, args)

      {:added, task, added}
    end
  end

  # Somebody the escalation names who is a candidate already keeps their row, and the row keeps
  # what the escalation rests on beside what it had: what named them first may have ended since.
  # Returns the ids whose row gained something.
  defp add_bases(resources, rows, remaining, existing, scope) do
    for attrs <- rows,
        principal = %{type: attrs.principal_type, id: attrs.principal_id},
        principal in remaining,
        row = existing[principal],
        basis = AshBpmn.AssignmentResolver.merge_basis([row.basis, attrs.basis]),
        basis != row.basis do
      resources.task_candidate.add_basis!(row, %{basis: basis}, Scope.engine(scope))
      principal.id
    end
  end

  defp candidate_rows(resources, task, scope) do
    resources.task_candidate
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(task_id == ^task.id)
    |> Ash.read!(Scope.engine(scope))
    |> Map.new(&{%{type: &1.principal_type, id: &1.principal_id}, &1})
  end

  defp record_reached_nobody(resources, task, timer, scope, args, extra) do
    record_task_event(
      resources,
      task,
      :escalation_reached_nobody,
      scope,
      Map.merge(
        %{
          "key" => timer.key,
          "timer_kind" => "escalate",
          "candidates" => length(Notices.candidates(resources, task, scope)),
          "excluded" => task.excluded_principal_ids || []
        },
        extra
      )
    )

    record_fire(resources, task, :escalate, scope, args)
  end

  # `{:ok, principals}` when the answer is a list of declared principals; `{:failed, message}`
  # for anything else, including the old contract's bare `:ok`.
  defp invoke_escalation(resolver, task, ctx) do
    case resolver.escalate(task, ctx) do
      {:ok, principals} when is_list(principals) ->
        if Enum.all?(principals, &AshBpmn.AssignmentResolver.principal?/1) do
          {:ok, principals}
        else
          {:failed,
           "escalate/2 returned principals of an undeclared shape: " <>
             inspect(principals, limit: 5)}
        end

      {:error, reason} ->
        {:failed, inspect(reason, limit: 5)}

      other ->
        {:failed,
         "escalate/2 returned an undeclared shape: #{inspect(other, limit: 5)}; " <>
           "it answers {:ok, [principal]} or {:error, reason}"}
    end
  rescue
    # Narrow by construction: this wraps the host's callback and nothing else, so what it
    # catches is a handler that blew up and never a failure of ours.
    e -> {:failed, Exception.message(e)}
  end

  defp held_by(%{status: :claimed, assignee_type: type, assignee_id: id})
       when not is_nil(type) and not is_nil(id),
       do: %{"type" => to_string(type), "id" => id}

  defp held_by(_task), do: nil

  defp principal_data(%{type: type, id: id}), do: %{"type" => to_string(type), "id" => id}

  defp principal_from_data(%{"type" => "team", "id" => id}), do: %{type: :team, id: id}
  defp principal_from_data(%{"id" => id}), do: %{type: :user, id: id}

  defp keyed_event(resources, task, kind, key, scope) do
    resources.process_event
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(task_id == ^task.id and kind == ^kind)
    |> Ash.read!(Scope.engine(scope))
    |> Enum.find(&(&1.data["key"] == key))
  end

  defp fired?(resources, task, key, scope),
    do: keyed_event(resources, task, :timer_fired, key, scope) != nil

  defp record_task_event(resources, task, kind, scope, data) do
    resources.process_event.create!(
      %{
        instance_id: task.instance_id,
        token_id: task.token_id,
        node_id: task.node_id,
        task_id: task.id,
        kind: kind,
        data: data
      },
      Scope.engine(scope)
    )
  end

  defp notice_opts(%Oban.Job{args: args}), do: [late: args["late"] == true]

  # What `escalate/2` is handed (DESIGN.md §11.6): the tenant to resolve in, the instance and
  # its subject (loaded with the node's `ash:load`, as a gateway at that node would see it), the
  # task's current candidates and its exclusions, and which timer fired.
  defp escalation_ctx(resources, task, scope, timer) do
    instance = load_instance(resources, task, scope)
    node = instance && node_config(resources, instance, task, scope)

    {:ok,
     %{
       tenant: scope.tenant || Map.get(task, :organization_id),
       instance: instance,
       subject: AshBpmn.Subject.load(instance || task, scope, (node && node["load"]) || []),
       task: task,
       candidates: Notices.candidates(resources, task, scope),
       exclusions: task.excluded_principal_ids || [],
       timer: timer,
       actor: scope.actor,
       assigns: %{}
     }}
  rescue
    # The resolver is not asked about a subject nobody could read. Recorded and retried, as an
    # answer it could not give is.
    e in AshBpmn.SubjectUnreadable -> {:failed, Exception.message(e)}
  end

  # The firing's identity (DESIGN.md §11.4). "index" is the timer's position in its node's
  # `ash:timers`, carried in the job args since timers had keys. A job armed before then has
  # none: it is the first timer of its kind on the node, and an approval's escalation is its
  # first timer.
  defp timer_info(resources, task, args, scope) do
    kind = args["kind"]

    index =
      case args["index"] do
        index when is_integer(index) ->
          index

        _ ->
          instance = load_instance(resources, task, scope)
          node = instance && node_config(resources, instance, task, scope)
          legacy_index(node, kind)
      end

    repetition = args["repetition"] || 1

    %{
      kind: timer_kind(kind),
      index: index,
      repetition: repetition,
      # A job that carries its key was armed with it; one armed before keys is given the same
      # shape, `<task id>/<node id>/<timer index>/<repetition>`.
      key: args["key"] || "#{task.id}/#{task.node_id}/#{index}/#{repetition}"
    }
  end

  defp legacy_index(%{"timers" => timers}, kind) when is_list(timers),
    do: Enum.find_index(timers, &(&1["kind"] == kind)) || 0

  defp legacy_index(_node, _kind), do: 0

  defp timer_kind("remind"), do: :remind
  defp timer_kind("escalate"), do: :escalate
  defp timer_kind("expire"), do: :expire
  defp timer_kind(_), do: :unknown

  defp node_config(resources, instance, task, scope) do
    resources.definition
    |> AshBpmn.DefinitionLoader.load!(instance.definition_id, instance, scope)
    |> Map.get(:graph)
    |> get_in(["nodes", task.node_id])
  end

  defp load_instance(_resources, %{instance_id: nil}, _scope), do: nil

  defp load_instance(resources, task, scope) do
    resources.instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^task.instance_id)
    |> Ash.read_one!(Scope.engine(scope))
  end

  # Terminates the ledger row for a timer that has just fired.
  #
  # A job armed since §11 carries its row's id, and is recorded by it: a task may have two
  # timers of the same kind (two reminders, or the repetitions of one), and a lookup by kind
  # cannot tell them apart. A job armed before carries no id and is looked up by (task, kind),
  # earliest due first.
  #
  # Losing is ordinary: a redelivered worker finds the row already terminal, and the firing it
  # is re-running has already happened.
  defp record_fire(resources, task, kind, scope, args) do
    if resources.timer_job do
      row =
        case args["timer_job_id"] do
          # A job with a key but no row id names its row by the key; only a job from before
          # §11 has neither, and takes the earliest of its kind.
          nil ->
            resources.timer_job
            |> Ash.Query.for_read(:read)
            |> Ash.Query.filter(task_id == ^task.id and kind == ^kind and status == :scheduled)
            |> Ash.Query.sort(due_at: :asc)
            |> Ash.read!(Scope.engine(scope))
            |> Enum.find(&(is_nil(args["key"]) or &1.data["key"] == args["key"]))

          _id ->
            TimerLedger.own_row(resources, args, scope)
        end

      TimerLedger.record_fired(resources, row, scope)
    end

    :ok
  end
end
