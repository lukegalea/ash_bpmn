# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.SweepWorker do
  @moduledoc """
  Oban worker that hands on steps that have lost their job, and reports waits nothing will
  ever end. Safe to put on a cron: a healthy step is left alone however often it runs.

  A step is carried by one `AshBpmn.Runtime.AdvanceWorker` job, and the first question about
  any token is whether it still has it:

    * An `:active` token with no live job has been dropped -- its job was cancelled, or
      discarded with its attempts spent before the claim. The advance is enqueued again, once
      the token has been `:active` for a minute: a retried instance's token is committed a
      moment before its job.

    * An `:executing` token with no live job, whose claim is older than
      `AshBpmn.Config.claim_timeout/0`, was claimed by a worker that is gone and left nothing
      to hand the claim back. The sweep takes it back (`:recover`) and enqueues the advance.
      The attempt count survives, so a node that kills its worker every time still reaches
      `max_attempts` and fails its instance rather than looping.

    * A `:waiting` token is *parked*. No job is queued for it by design, and it may sit
      that way for months. It is not stuck, and re-enqueueing an advance for it would
      carry it past a wait that never happened. The only thing that can be wrong with a
      parked token is that the thing meant to wake it is gone: a timer wait with no live wake
      job is reported, once, and deliberately not repaired -- see `report_orphaned_wait/4`.

  ## What counts as a live job

  An advance job for the token's instance and node that is `scheduled` (which is also how Oban
  keeps a snoozed one), `available`, `retryable` or `executing`. By node rather than by token id
  alone, because an advance job whose own token has moved on runs whichever token stands at its
  node: two branches arriving at one node can both be carried by jobs naming one of them. Where
  several tokens stand at one node, as in a multi-instance activity, the one that lost its job
  is handed on when the others' jobs have finished.

  An `executing` job is live for an hour, or `claim_timeout` if that is longer. Its worker may
  be dead, and the sweep cannot tell. Oban's `Lifeline` is what says so: it puts the job back, and
  the job then takes its own claim back. The hour is `Lifeline`'s own default, and bounds
  the wait on a host that does not run it.

  The question is asked twice: once for a whole batch with a plain read, so that a healthy step
  costs no lock, and again on the token re-read under its instance's lock, in the order every other step takes
  (`AshBpmn.LockOrder`). Two sweeps at once therefore enqueue one job.

  ## What one sweep costs, and what it returns

  Running instances are read 200 at a time, and each batch is four queries: the instances, their
  live tokens, the advance jobs and the timers' wake jobs. Each step is then handed on in a
  transaction of its own. One that cannot be is logged and the sweep goes on, and the job then
  ends in an error naming how many there were: the next one tries them again. With `max_attempts: 1` there is no retry of the sweep itself, only the next tick.

  A sweep is not queued while another is waiting or running (`unique`). Overlap would be
  harmless, for the reason above, and would double the reads. The window is ten minutes rather
  than for ever, so a sweep whose node died does not keep the next ones away. The workers that
  carry a step declare no `unique:`, because a job not inserted there is a step lost; a sweep
  not inserted is made up for by the next.

  ## Finding out whether a job exists

  Production matches on `oban_jobs.args` containment; inline test mode reads the ETS store
  that stands in for the table (`AshBpmn.Runtime.Oban.live_args/3`). On `args` and not on the
  `meta` that `AshBpmn.Runtime.Oban.cancel_all/1` matches on, because advance and catch-timer
  jobs are inserted with no `meta` at all: a match on it would find nothing for any token.
  """

  use Oban.Worker,
    max_attempts: 1,
    unique: [period: 600, states: [:scheduled, :available, :executing, :retryable]]

  require Ash.Query
  require Logger

  alias AshBpmn.{Config, DefinitionLoader, FlightView, Scope}
  alias AshBpmn.Runtime.{AdvanceWorker, CatchTimerWorker, Step}
  alias AshBpmn.Runtime.Oban, as: BpmnOban

  @batch 200

  # How long an `:active` token may be without a job before that means anything. The engine
  # commits the two together, except in `AshBpmn.retry_instance/2`, and on a host whose Oban
  # uses another repo.
  @lost_job_grace_seconds 60

  # How long an `executing` job is taken at its word; see the moduledoc.
  @executing_seconds 3_600

  # A parked token with no job is only suspicious once it has had time to acquire one. The
  # advance worker parks the token and inserts the wake job as two separate effects, so a
  # sweep landing between them sees a parked token with nothing scheduled and is entirely
  # wrong about it. A minute is orders of magnitude longer than that window and orders of
  # magnitude shorter than any wait worth modelling.
  @orphan_grace_seconds 60

  # Only a timer wait can be judged by the absence of a job. `subscription_signature` is
  # `"timer:<node_id>"` for a timer catch and nil for a user task (see
  # `Interpreter.intermediate_catch_event/4` and the user task clause above it). A user
  # task's token is woken by someone completing the task, and a correlated wait by an
  # arriving event; for both, no job was ever supposed to exist, so its absence says
  # nothing.
  @timer_signature_prefix "timer:"

  def queue, do: Config.queue()

  @impl true
  def perform(_job) do
    resources = AshBpmn.Runtime.DomainResolver.resolve!()

    # The sweep is deliberately cross-tenant: it recovers work stranded by a
    # restart, and a restart does not respect tenant boundaries. The resource
    # macros declare `global? true`, so this read is legal without a tenant --
    # and each instance's own scope is picked up below, so every *write* the
    # sweep makes lands in the right tenant.
    case sweep_from(resources, nil, Scope.system(:sweep), 0) do
      0 -> {:ok, :swept}
      failed -> {:error, "#{failed} token(s) could not be swept; each is in the log"}
    end
  end

  # One batch of running instances by id, and then the ones after it. Returns how many tokens
  # failed.
  defp sweep_from(resources, after_id, scope, failed) do
    instances = running_instances(resources, after_id, scope)
    by_id = Map.new(instances, &{&1.id, &1})

    failed =
      resources
      |> live_tokens(Map.keys(by_id), scope)
      |> Enum.filter(&overdue?/1)
      |> without_jobs()
      |> Enum.reduce(failed, fn token, failed ->
        instance = Map.fetch!(by_id, token.instance_id)
        instance_scope = Scope.from_record(instance, actor: scope.actor)

        case sweep_token(resources, token, instance, instance_scope) do
          :ok -> failed
          :failed -> failed + 1
        end
      end)

    if length(instances) < @batch,
      do: failed,
      else: sweep_from(resources, List.last(instances).id, scope, failed)
  end

  defp running_instances(resources, after_id, scope) do
    resources.instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(status == :running)
    |> then(&if(after_id, do: Ash.Query.filter(&1, id > ^after_id), else: &1))
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(@batch)
    |> Ash.read!(Scope.engine(scope))
  end

  defp live_tokens(_resources, [], _scope), do: []

  defp live_tokens(resources, instance_ids, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id in ^instance_ids)
    |> Ash.Query.filter(status in [:active, :executing, :waiting])
    |> Ash.read!(Scope.engine(scope))
  end

  # Each token on its own, so one that cannot be written -- or whose host raises -- costs
  # itself and not the instances after it.
  defp sweep_token(resources, token, instance, scope) do
    result =
      case token.status do
        :waiting -> report_orphaned_wait(resources, token, instance, scope)
        _ -> hand_on(resources, token, instance, scope)
      end

    case result do
      {:error, reason} when reason != :instance_gone -> failed(token, describe(reason))
      _ -> :ok
    end
  rescue
    error -> failed(token, Exception.message(error))
  catch
    :exit, reason -> failed(token, Exception.format_exit(reason))
  end

  defp failed(token, why) do
    Logger.error(
      "ash_bpmn sweep: token #{token.id} at #{token.node_id} of instance " <>
        "#{token.instance_id} could not be swept: #{why}"
    )

    :failed
  end

  defp describe(%{__exception__: true} = error), do: Exception.message(error)
  defp describe(reason), do: inspect(reason)

  # ── Which tokens have something wrong with them ──────────────────────────

  # Long enough in its status for a missing job to mean something.
  defp overdue?(%{status: :active} = token),
    do: seconds_in_status(token) >= @lost_job_grace_seconds

  defp overdue?(%{status: :executing} = token),
    do: seconds_in_status(token) >= Config.claim_timeout()

  defp overdue?(%{status: :waiting} = token), do: timer_wait?(token) and past_grace?(token)
  defp overdue?(_token), do: false

  # The tokens nothing live carries, or will wake. One query for the steps and one for the waits.
  defp without_jobs(tokens) do
    {waits, steps} = Enum.split_with(tokens, &(&1.status == :waiting))

    believed_for = max(@executing_seconds, Config.claim_timeout())
    since = DateTime.add(DateTime.utc_now(), -believed_for, :second)

    without(steps, AdvanceWorker, ["instance_id", "node_id"], executing_since: since) ++
      without(waits, CatchTimerWorker, ["token_id"], [])
  end

  defp without(tokens, worker, keys, opts) do
    named = fn token ->
      Map.take(
        %{
          "instance_id" => token.instance_id,
          "node_id" => token.node_id,
          "token_id" => token.id
        },
        keys
      )
    end

    live =
      worker
      |> BpmnOban.live_args(tokens |> Enum.map(named) |> Enum.uniq(), opts)
      |> MapSet.new(&Map.take(&1, keys))

    Enum.reject(tokens, &MapSet.member?(live, named.(&1)))
  end

  # ── A step that has lost its job ─────────────────────────────────────────

  # The instance before its token, as every other step takes them. The event and the job commit
  # together, so a sweep that dies between them leaves neither.
  #
  # The same question again, of the row under the lock: a step that moved since the batch was
  # read, or was claimed, or was given a job, answers no this time.
  defp hand_on(resources, token, instance, scope) do
    Step.transaction(
      resources,
      fn locked ->
        current = lock_token(resources, token, scope)

        if locked.status == :running and current != nil and current.status != :waiting and
             overdue?(current) and without_jobs([current]) != [],
           do: enqueue_again(resources, current, locked, scope),
           else: :left_alone
      end,
      lock: {instance.id, scope}
    )
  end

  defp lock_token(resources, token, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^token.id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one!(Scope.engine(scope))
  end

  defp enqueue_again(resources, token, instance, scope) do
    case task_outcome(resources, token, instance, scope) do
      {:ok, outcome} ->
        token = take_back(resources, token, instance, scope)

        args = %{
          "instance_id" => instance.id,
          "token_id" => token.id,
          "node_id" => token.node_id
        }

        args = if outcome, do: Map.put(args, "task_outcome", outcome), else: args
        {:ok, _job} = BpmnOban.insert(AdvanceWorker, Scope.to_job_args(scope, args))
        :handed_on

      :unknown ->
        report_once(resources, token, instance, scope, %{"problem" => "outcome_unknown"})
    end
  end

  defp take_back(resources, %{status: :active} = token, instance, scope) do
    record!(resources, token, instance, scope, %{
      "problem" => "lost_job",
      "active_for_seconds" => seconds_in_status(token)
    })

    token
  end

  # The take-back is a compare-and-set on the status and attempt count, under the row lock that
  # read them. It matters when the worker was slow rather than gone: its own step re-reads the
  # token and goes ahead only if the attempt count is still the one it claimed at, so once this
  # advance has claimed, the slow worker writes nothing and its job ends `:claim_lost`. The host
  # action has then run twice, once in each worker; the token cannot move twice.
  defp take_back(resources, %{status: :executing} = token, instance, scope) do
    recovered = resources.token.recover!(token, Scope.engine(scope))

    record!(resources, token, instance, scope, %{
      "problem" => "stale_claim",
      "claimed_for_seconds" => seconds_in_status(token),
      "attempts" => token.attempts
    })

    FlightView.token_moved(instance, recovered)
    recovered
  end

  # The outcome of the human task this token came from, which only the lost job carried to the
  # node after it. A gateway there reads it as `task.outcome`, and without it would take its
  # default flow: an approval handed on as a refusal.
  #
  # A token names the task's own token as its parent, so the answer is on the task. One made
  # before tokens did is answered by its last job, if Oban still has it. Failing both, with a
  # task decided on the way here, the outcome may be lost, and a person decides.
  defp task_outcome(resources, token, instance, scope) do
    case tasks_before(resources, token, instance, scope) do
      [] ->
        {:ok, nil}

      decided ->
        own = Enum.find(decided, &(&1.token_id == token.parent_token_id))

        cond do
          token.parent_token_id -> {:ok, outcome_of(own)}
          args = last_args(token) -> {:ok, args["task_outcome"]}
          true -> :unknown
        end
    end
  end

  # An expiry decides the task and sends its token on without an outcome.
  defp outcome_of(nil), do: nil
  defp outcome_of(%{outcome: "expired", decided_by_id: nil}), do: nil
  defp outcome_of(%{outcome: outcome}), do: outcome

  defp tasks_before(resources, token, instance, scope) do
    graph =
      DefinitionLoader.load!(resources.definition, instance.definition_id, instance, scope).graph

    nodes =
      for {_id, %{"to" => to, "from" => from}} <- graph["flows"] || %{},
          to == token.node_id,
          get_in(graph, ["nodes", from, "type"]) == "userTask",
          do: from

    if nodes == [] do
      []
    else
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        instance_id == ^instance.id and node_id in ^nodes and status == :completed
      )
      |> Ash.read!(Scope.engine(scope))
    end
  end

  defp last_args(token), do: BpmnOban.last_args(AdvanceWorker, %{"token_id" => token.id})

  defp record!(resources, token, instance, scope, data) do
    resources.process_event.create!(
      %{
        instance_id: instance.id,
        token_id: token.id,
        node_id: token.node_id,
        kind: :sweep_recovered,
        data: data
      },
      Scope.engine(scope)
    )
  end

  # `updated_at` is when the token entered its status: becoming `:active` and the claim are each
  # the last write a token in that status receives.
  defp seconds_in_status(%{updated_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :second)

  defp seconds_in_status(%{updated_at: %NaiveDateTime{} = at}),
    do: NaiveDateTime.diff(NaiveDateTime.utc_now(), at, :second)

  # ── A wait whose waker is gone ───────────────────────────────────────────

  # Reported, never repaired -- and that is a decision, not a gap.
  #
  # Re-arming the timer means inventing a deadline, because the one the modeller wrote is in
  # the job that vanished. Both available guesses are wrong in ways the engine cannot detect
  # from here. Firing immediately runs the entire downstream of the process -- host actions,
  # not the engine's -- on the strength of the sweep's belief that the wait elapsed, and
  # nothing the engine does afterwards can un-send what the host sent. Waiting the full
  # duration again silently doubles a deadline someone wrote down, invisibly, which is how a
  # two-day escalation becomes a four-day one that nobody can account for. Recomputing
  # `parked_at + seconds` from the definition looks like a third option and is the first one
  # wearing a hat: for any orphan old enough to be detectable, that instant is already past,
  # so the timer fires immediately.
  #
  # So the row says what is wrong and how long it has been wrong, and a person decides. A
  # timer that never fires is a stalled process, which is bad. A timer fired on the sweep's
  # guess is a process that did the wrong thing, which is worse and is not reversible.
  defp report_orphaned_wait(resources, token, instance, scope) do
    report_once(resources, token, instance, scope, %{
      # Named, because the other writers of `:sweep_recovered` mean the opposite thing --
      # "this was recovered" versus "this cannot be recovered from here".
      "problem" => "orphaned_wait",
      "subscription_signature" => token.subscription_signature,
      "parked_at" => token.parked_at && DateTime.to_iso8601(token.parked_at),
      # The point of the row. "Parked" is not a condition; "parked for forty days
      # against a four-hour timer" is, and that is the difference between something a
      # monitor catches and something a customer reports.
      "age_seconds" => age_seconds(token)
    })
  end

  # The sweep runs on a cron and does not repair what it reports, so without this one orphan
  # writes one row per tick forever: at a minute's cadence a wait stuck for a month buries its
  # own diagnosis under forty thousand copies of itself, and the log stops being the place you
  # look.
  defp report_once(resources, token, instance, scope, %{"problem" => problem} = data) do
    reported? =
      resources.process_event
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(token_id == ^token.id and kind == :sweep_recovered)
      |> Ash.read!(Scope.engine(scope))
      |> Enum.any?(&(Map.get(&1.data || %{}, "problem") == problem))

    unless reported?, do: record!(resources, token, instance, scope, data)
  end

  defp timer_wait?(%{subscription_signature: signature}) when is_binary(signature),
    do: String.starts_with?(signature, @timer_signature_prefix)

  defp timer_wait?(_token), do: false

  # A `:waiting` token with no `parked_at` was not written by the `:park` action -- a hand
  # edited row, or a migration that moved a status without the columns that give it meaning.
  # It therefore cannot be inside the park-then-insert window the grace period guards, and is
  # judged on the job alone.
  defp past_grace?(%{parked_at: nil}), do: true
  defp past_grace?(token), do: age_seconds(token) >= @orphan_grace_seconds

  defp age_seconds(%{parked_at: nil}), do: nil
  defp age_seconds(%{parked_at: at}), do: DateTime.diff(DateTime.utc_now(), at, :second)
end
