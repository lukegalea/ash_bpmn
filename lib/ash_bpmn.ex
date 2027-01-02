# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn do
  @moduledoc """
  Public facade for the ash_bpmn runtime engine.

  Provides functions for starting process instances, completing tasks,
  claiming tasks, delegating, cancelling, querying, and retrying.
  """

  require Ash.Query
  require Ash.Expr

  alias AshBpmn.Candidacy
  alias AshBpmn.Config
  alias AshBpmn.ExecutionContext
  alias AshBpmn.FlightView

  alias AshBpmn.Runtime.{
    AdvanceWorker,
    CallTree,
    DomainResolver,
    GiveUp,
    LiveTokens,
    MultiInstance,
    Oban,
    Recurrence,
    Reenqueue,
    Routing,
    Step
  }

  alias AshBpmn.Scope
  alias AshBpmn.Standing

  # ── Instance lifecycle ───────────────────────────────────────────────────

  @doc """
  Starts a new process instance for the given process key.

  Options:
    * `:process` — process key (required)
    * `:subject` — the subject record (required)
    * `:actor` — the user starting the process
    * `:tenant` — organization/tenant id. Set on the instance, its first token
      and its events, and carried in the args of every job this start enqueues —
      so it survives into the advance worker, which runs long after this call
      has returned.
  """
  @spec start_instance!(module(), keyword()) :: map()
  def start_instance!(domain, opts) do
    # Re-raise the original exception rather than letting a `{:ok, _} =` match turn it into a
    # MatchError. The README says the bang variants do this; they did not, and the difference
    # matters -- a MatchError wrapping a RuntimeError hides both the message and the
    # stacktrace of the thing that actually went wrong, which for a failing node is the only
    # information anyone wants.
    case start_instance(domain, opts) do
      {:ok, instance} -> instance
      {:error, %{__exception__: true} = exception} -> raise exception
      {:error, reason} -> raise "AshBpmn.start_instance! failed: #{inspect(reason)}"
    end
  end

  @doc """
  Options beyond `:process` / `:definition` / `:definition_id` and `:subject`:

    * `:actor` — the authority the engine acts with.
    * `:started_by_id` — who is *accountable* for the process existing. Defaults to the
      actor's id, and is worth setting separately whenever the two differ: a process started
      by a trigger runs as a non-human actor but was caused by a person, and a system actor
      has no id to fall back on.
    * `:tenant`, `:correlation_id`.
    * `:subject_type` / `:subject_id` — an alternative to `:subject` for callers that have the
      identity but not the record. The type is `to_string(module)`; any other string names
      nothing that can be read, and the process fails at its first step. A call activity
      starting a child uses these, because the parent already read the subject and re-reading
      it to hand it over would be a query to produce something it has.
    * `:version` — with `:process`, start that published version of the key rather than the
      latest. A call activity with a pinned binding passes it. A version that is a draft, has
      been retired or does not exist is refused, as a key with nothing published is.
    * `:parent_instance_id` / `:parent_token_id` — set by a call activity, so the child's
      completion knows which token is waiting for it. A call activity also passes its
      instance's `started_by_id`, so the child is accountable to whoever started the parent.
    * `:trigger_depth` — how many hops produced this instance. Inherited and incremented by
      anything that starts a process from a process; the bound that stops a cycle.
    * `:execution_context` — `:live`, `:scenario`, `:eval` or `:shadow`
      (`AshBpmn.ExecutionContext`). Pass `:live` where real work starts. Without one the
      instance runs, but every service and send task it reaches is refused: an effect is never
      assumed live. Any other value is refused at the start. A call activity's child and a
      restart's successor take their instance's context, never one of their own.
  """
  @spec start_instance(module(), keyword()) :: {:ok, map()} | {:error, term()}
  def start_instance(domain, opts) do
    subject = Keyword.get(opts, :subject)

    if is_nil(subject) and is_nil(opts[:subject_type]) do
      raise ArgumentError, "start_instance/2 needs either :subject or :subject_type/:subject_id"
    end

    scope = %{Scope.from_opts(opts) | domain: domain}

    {:ok, resources} = AshBpmn.Resources.for_domain(domain)

    case resolve_definition(resources, opts, scope) do
      {:error, reason} ->
        {:error, reason}

      {:ok, definition} ->
        subject_ref = %{
          subject_type: (subject && subject.__struct__ |> to_string()) || opts[:subject_type],
          subject_id: (subject && subject.id) || opts[:subject_id]
        }

        case Recurrence.key(definition, subject_ref, scope) do
          {:ok, recurrence_key} ->
            start_in_step(resources, definition, subject_ref, recurrence_key, opts, scope)

          {:error, reason} ->
            {:error, ArgumentError.exception(reason)}
        end
    end
  rescue
    e -> {:error, e}
  end

  defp start_in_step(resources, definition, subject_ref, recurrence_key, opts, scope) do
    actor = Keyword.get(opts, :actor)

    # One step: the instance, its first token, `:instance_started` and the first advance
    # job commit together, so a start that dies halfway leaves no instance with no token,
    # and no token with no job to carry it. A recurring start supersedes its earlier open run
    # inside the same step (`AshBpmn.Runtime.Recurrence`), so a start that fails supersedes
    # nothing.
    Step.transaction(resources, fn ->
      if recurrence_key,
        do: Recurrence.lock!(resources, scope, definition.key, recurrence_key)

      # Create instance
      instance =
        resources.instance.create!(
          %{
            definition_id: definition.id,
            process_key: definition.key,
            recurrence_key: recurrence_key,
            subject_type: subject_ref.subject_type,
            subject_id: subject_ref.subject_id,
            parent_instance_id: opts[:parent_instance_id],
            parent_token_id: opts[:parent_token_id],
            trigger_depth: opts[:trigger_depth] || 0,
            execution_context: opts[:execution_context],
            # The actor and the person accountable are not the same thing, and conflating
            # them breaks two legitimate cases: an engine or system actor has no `:id` at
            # all and would raise here, and a process started on someone's behalf should
            # name *them* rather than whatever authority started it. So `:started_by_id`
            # can be given explicitly, and the actor is only the fallback.
            #
            # This is the same distinction a host's audit layer already draws between
            # `created_by` and `created_on_behalf_by`.
            started_by_id: Keyword.get(opts, :started_by_id) || actor_id(actor),
            # The instance has carried a `correlation_id` attribute, and its create action
            # has accepted one, since the resource was written -- but nothing ever passed
            # it, so every process was an orphan in the host's trace. A process started by
            # a request, or by an event, belongs to the operation that started it.
            correlation_id: Keyword.get(opts, :correlation_id)
          },
          Scope.engine(scope)
        )

      # Reload instance to get fresh state
      instance =
        resources.instance
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(id == ^instance.id)
        |> Ash.read_one!(Scope.engine(scope))

      # Create initial token at the start node
      start_node = definition.graph["start"]

      token =
        resources.token.create!(
          %{
            instance_id: instance.id,
            node_id: start_node,
            status: :active
          },
          Scope.engine(scope)
        )

      FlightView.token_moved(instance, token)

      recurrence =
        if recurrence_key,
          do: %{"recurrence" => Recurrence.supersede_open!(resources, instance, scope)},
          else: %{}

      # Record instance_started event
      resources.process_event.create!(
        %{
          instance_id: instance.id,
          kind: :instance_started,
          data:
            Map.merge(
              %{
                # The definition's own key rather than the caller's argument: a host that
                # passed a definition directly never supplied one, and the key on the row is
                # the authoritative answer either way.
                "process_key" => definition.key,
                "definition_version" => definition.version
              },
              recurrence
            )
        },
        Scope.engine(scope)
      )

      # Enqueue first advance. The tenant rides in the job args because the
      # worker runs in a different process, quite possibly on a different node
      # and after a restart -- there is nothing left for it to infer one from.
      Oban.insert(
        AdvanceWorker,
        Scope.to_job_args(scope, %{
          "instance_id" => instance.id,
          "token_id" => token.id,
          "node_id" => start_node
        })
      )

      instance
    end)
    |> case do
      # Reloaded after the commit rather than inside it: in inline mode the first advance
      # runs at the commit, and the caller is owed the state it left behind.
      {:ok, instance} ->
        {:ok,
         resources.instance
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id == ^instance.id)
         |> Ash.read_one!(Scope.engine(scope))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ── Task operations ──────────────────────────────────────────────────────

  @doc """
  Completes a human task (process-bound or standalone).

  Who may complete it depends on its state (see `AshBpmn.Candidacy`):

    * **open** — a candidate: a candidate row names the actor or one of their
      teams, and the task does not exclude them. The task is claimed for the
      actor on the way, with its `:task_claimed` event.
    * **claimed** — the holder: the actor, or one of their teams, is the
      assignee.

  Anyone else is refused with an `ArgumentError`, and nothing is written. So is
  a person the host's resolver says no longer qualifies
  (`c:AshBpmn.AssignmentResolver.still_candidate/2`).

  Options:
    * `:outcome` — required outcome (an atom or a string; stored and read back as a string)
    * `:comment` — optional comment
    * `:actor` — required, the user completing the task
    * `:tenant` — see `AshBpmn.Scope`; defaults to the task's own
  """
  @spec complete_task!(map(), keyword()) :: map()
  def complete_task!(task, opts) do
    task |> complete_task(opts) |> unwrap!()
  end

  # The `{:ok, _} | {:error, _}` functions below rescue and return the exception
  # itself, so the bang variants can re-raise it and callers keep the original
  # error type — an `ArgumentError` from a candidacy check stays an
  # `ArgumentError` rather than becoming a `MatchError`.
  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, exception}), do: raise(exception)

  @spec complete_task(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def complete_task(task, opts),
    do: complete_then(task, opts, fn completed, _scope -> completed end)

  # `fun` runs in the completion's own step: if it raises, the task is still open.
  defp complete_then(task, opts, fun) do
    outcome = Keyword.fetch!(opts, :outcome)
    comment = Keyword.get(opts, :comment)
    actor = Keyword.fetch!(opts, :actor)

    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)

    # One step: the decision, its events, the timers it cancels, the wake of the token and
    # whatever the token does next commit together, under the instance's lock. Completing a
    # task is the human half of a node step, and a crash in the middle of it used to leave a
    # completed task whose token never moved.
    in_step(resources, task.instance_id, scope, fn ->
      resources |> do_complete_task(task, outcome, comment, actor, scope) |> fun.(scope)
    end)
  rescue
    e -> {:error, e}
  end

  defp in_step(resources, nil, scope, fun),
    do: Step.transaction(resources, fun, lock: {nil, scope})

  defp in_step(resources, instance_id, scope, fun),
    do: Step.transaction(resources, fn _locked -> fun.() end, lock: {instance_id, scope})

  defp do_complete_task(resources, task, outcome, comment, actor, scope) do
    # Reload so we complete against current state, not a struct the caller may
    # have been holding since before the task's timers were attached.
    task = reload_task!(resources, task, scope)

    principals = Candidacy.for_actor(actor, scope)
    authority = escalation_authority(resources, task, principals, scope)

    # A task may be completed without an explicit claim, by a candidate; record the implicit
    # claim so the event log still shows who took it before deciding. A claimed task is
    # completed only by whoever holds it.
    task =
      case task.status do
        :open ->
          ensure_candidate!(resources, task, principals, scope)
          Standing.ensure!(resources, task, principals, user(actor), :complete, scope)
          claim_for!(resources, task, actor, scope)

        :claimed ->
          ensure_holder!(task, principals)
          Standing.ensure!(resources, task, principals, user(actor), :complete, scope)
          task

        # Decided or cancelled: the `:complete` action refuses it with the reason.
        _other ->
          task
      end

    completed =
      resources.human_task.complete!(
        task,
        %{outcome: outcome, comment: comment, decided_by_id: actor.id},
        Scope.engine(scope)
      )

    record_task_event(
      resources,
      completed,
      :task_completed,
      Map.merge(
        %{
          "outcome" => outcome,
          "decided_by_id" => actor.id,
          "comment" => comment
        },
        authority
      ),
      scope
    )

    # Usage rule 6: a completion path cancels the task's outstanding timers.
    # The cancellation is also *recorded*, so the log shows not just that the
    # task was decided but that its escalate/expire clocks were stopped with it.
    cancel_task_timers(resources, completed, :task_decided, scope)

    # If this is a process task, advance the token
    if completed.token_id do
      advance_token_after_task(resources, completed, outcome, scope)
    end

    completed
  end

  @doc """
  Withdraws a standalone task nobody needs to decide any more: what it asked about was
  settled another way.

  An open or claimed task becomes `:cancelled`, and its timers are cancelled with it. A
  `:task_cancelled` event records the reason and who withdrew it. No outcome is recorded and
  no `on_complete` action fires. A task already decided, expired or cancelled is refused with
  `{:error, exception}`, and so is a process's task: its token waits for it, so end that with
  `cancel_instance/2`.

  This does not ask whether the actor may withdraw the task. Call it from the host action
  that settled the matter, inside that action's authorization.

  Options:
    * `:reason` — required, why, as a string
    * `:actor` — who withdrew it; its id is recorded
    * `:tenant` — see `AshBpmn.Scope`; defaults to the task's own
  """
  @spec withdraw_task(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def withdraw_task(task, opts) do
    reason = Keyword.fetch!(opts, :reason)
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)

    if task.instance_id do
      {:error,
       ArgumentError.exception("a process's task is ended by its process: use cancel_instance/2")}
    else
      in_step(resources, nil, scope, fn ->
        # Reloaded, so the timers cancelled are the ones the task has now.
        task = reload_task!(resources, task, scope)
        withdrawn = resources.human_task.cancel!(task, Scope.engine(scope))
        data = %{"reason" => reason, "cancelled_by_id" => actor_id(opts[:actor])}
        record_task_event(resources, withdrawn, :task_cancelled, data, scope)
        cancel_task_timers(resources, withdrawn, :task_cancelled, scope)
        withdrawn
      end)
    end
  rescue
    e -> {:error, e}
  end

  @doc """
  Decides a standalone approval task.

  Identical to complete_task! but also fires the on_complete action ref
  for standalone approvals (where instance_id is nil).

  Firing it is an effect, so it needs `:execution_context` in `opts`, and it must be `:live`
  (`AshBpmn.ExecutionContext`); the invoker finds it at `ctx[:execution_context]`. A
  standalone approval has no process to declare a stub, so any other context, and a missing
  or unknown one, is refused with `{:error, %AshBpmn.EffectRefused{}}` before the task is
  completed. A decision that fires nothing needs no context.
  """
  @spec decide!(map(), keyword()) :: map()
  def decide!(task, opts) do
    task |> decide(opts) |> unwrap!()
  end

  @spec decide(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def decide(task, opts) do
    outcome = Keyword.fetch!(opts, :outcome)
    actor = Keyword.fetch!(opts, :actor)
    action_ref = on_complete_action(task, outcome)

    # Read before the decision commits: the action it fires is handed the subject, and a
    # decision whose subject cannot be read is refused rather than recorded and not acted on.
    read_subject = fn completed, scope ->
      {completed, action_ref && AshBpmn.Subject.load(completed, scope)}
    end

    with :ok <- standalone_effect_allowed(action_ref, opts[:execution_context]),
         {:ok, {completed, subject}} <- complete_then(task, opts, read_subject) do
      if action_ref do
        invoker = Config.action_invoker!()

        ctx = %{
          subject: subject,
          actor: actor,
          instance: nil,
          task: completed,
          assigns: %{"task" => %{"outcome" => outcome}},
          execution_context: :live
        }

        invoker.invoke(action_ref, ctx)
      end

      {:ok, completed}
    end
  end

  # The action a standalone approval fires for this outcome, or nil: a process task fires
  # nothing (its process carries on instead), nor does an outcome with no action.
  defp on_complete_action(%{instance_id: nil, on_complete: %{} = on_complete}, outcome),
    do: on_complete[to_string(outcome)]

  defp on_complete_action(_task, _outcome), do: nil

  defp standalone_effect_allowed(nil, _context), do: :ok

  defp standalone_effect_allowed(action_ref, context) do
    case ExecutionContext.cast(context) do
      {:ok, :live} ->
        :ok

      {:ok, other} ->
        {:error,
         %AshBpmn.EffectRefused{action: action_ref, execution_context: other, reason: :not_live}}

      {:error, problem} ->
        {:error, %AshBpmn.EffectRefused{action: action_ref, reason: problem}}
    end
  end

  @doc """
  Claims an open human task for the actor.

  The actor must be a candidate: a `:user` candidate row names them, or a
  `:team` row names one of their teams (`c:AshBpmn.AssignmentResolver.team_ids/2`),
  and the task does not exclude them. They must still qualify, if the host's
  resolver implements `c:AshBpmn.AssignmentResolver.still_candidate/2`.
  Otherwise the claim is refused with an `ArgumentError`.

  The claim and its `:task_claimed` event are written in one transaction, and
  the claim's UPDATE only matches a row that is still `:open`. Of two people
  claiming at once exactly one wins; the other gets an error
  (`Ash.Error.Changes.StaleRecord`, or a "no longer open" validation error when
  the other claim had already committed) and nothing is written for them.

  Options: `:actor` (required) and `:tenant` (defaults to the task's own).
  """
  @spec claim_task!(map(), keyword()) :: map()
  def claim_task!(task, opts) do
    task |> claim_task(opts) |> unwrap!()
  end

  @spec claim_task(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def claim_task(task, opts) do
    actor = Keyword.fetch!(opts, :actor)
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)

    in_step(resources, task.instance_id, scope, fn ->
      task = reload_task!(resources, task, scope)
      principals = Candidacy.for_actor(actor, scope)
      ensure_candidate!(resources, task, principals, scope)

      # A task that is not open is refused by the claim itself, with that reason.
      if task.status == :open,
        do: Standing.ensure!(resources, task, principals, user(actor), :claim, scope)

      claim_for!(resources, task, actor, scope)
    end)
  rescue
    e -> {:error, e}
  end

  # The claim and its event, written together. Callers are inside a step, so a failed event
  # write takes the claim back with it.
  defp claim_for!(resources, task, actor, scope) do
    claimed =
      resources.human_task.claim!(
        task,
        %{assignee_type: :user, assignee_id: actor.id},
        Scope.engine(scope)
      )

    record_claim_event(resources, claimed, actor, scope)
    cancel_start_deadlines(resources, claimed, scope)
    claimed
  end

  # A start deadline (`until="claimed"`, DESIGN.md §11.4) ends when somebody claims the task,
  # and is not re-armed if the task is released: "nobody has picked this up in fifteen minutes"
  # stopped being true at the claim. Completion deadlines keep running.
  #
  # The Oban jobs are found by the owner they carry in `meta`; the ledger rows by the `until`
  # they recorded, and cancelled with reason `:claimed`.
  defp cancel_start_deadlines(resources, task, scope) do
    AshBpmn.Runtime.Oban.cancel_all(%{"task_id" => task.id, "until" => "claimed"})

    if resources.timer_job do
      resources.timer_job
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(task_id == ^task.id and status == :scheduled)
      |> Ash.read!(Scope.engine(scope))
      |> Enum.filter(&((&1.data || %{})["until"] == "claimed"))
      |> Enum.each(&resources.timer_job.record_cancelled(&1, :claimed, Scope.engine(scope)))
    end

    :ok
  end

  defp ensure_candidate!(resources, task, principals, scope) do
    unless Candidacy.candidate?(resources, task, principals, scope) do
      raise ArgumentError,
            "actor is not a candidate for task #{task.id}" <> excluded_note(task, principals)
    end

    :ok
  end

  defp user(actor), do: %{type: :user, id: actor.id}

  defp ensure_holder!(task, principals) do
    unless Candidacy.holds?(task, principals) do
      raise ArgumentError,
            "actor does not hold task #{task.id}: it is claimed by " <>
              "#{task.assignee_type} #{task.assignee_id}" <> excluded_note(task, principals)
    end

    :ok
  end

  defp excluded_note(task, principals) do
    if Candidacy.excluded?(task, principals),
      do: " (the task excludes them: maker-checker)",
      else: ""
  end

  # Events are recorded for standalone approvals too — they have no instance,
  # but "who claimed, who decided" is exactly what the log is for.
  defp record_task_event(resources, task, kind, data, scope) do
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

    :ok
  end

  defp record_claim_event(resources, task, actor, scope) do
    authority = escalation_authority(resources, task, Candidacy.for_actor(actor, scope), scope)

    record_task_event(
      resources,
      task,
      :task_claimed,
      Map.merge(%{"assignee_id" => actor.id}, authority),
      scope
    )
  end

  # Whether the actor may act on this task only because an escalation added them (DESIGN.md
  # §11.6). Escalation widens who may act, which can reach past the role a control names; a
  # decision made on that authority must say so, or the record reads as though a designated
  # candidate decided. `%{"authority" => "escalation", "escalation_keys" => [...]}` when none
  # of the actor's principals was a candidate before an escalation added it, `%{}` otherwise.
  #
  # Reads the task's `:task_escalated` events and candidate rows. This is the completion and
  # claim path, not a policy check.
  defp escalation_authority(resources, task, principals, scope) do
    added =
      resources.process_event
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(task_id == ^task.id and kind == :task_escalated)
      |> Ash.Query.sort(recorded_at: :asc)
      |> Ash.read!(Scope.engine(scope))
      |> Enum.flat_map(fn event ->
        Enum.map(event.data["added"] || [], &{&1["id"], event.data["key"]})
      end)

    with [_ | _] <- added,
         ids = Candidacy.ids(principals),
         added_ids = Enum.map(added, &elem(&1, 0)),
         original =
           resources
           |> AshBpmn.Runtime.Notices.candidates(task, scope)
           |> Enum.map(& &1.id)
           |> Kernel.--(added_ids),
         false <- Enum.any?(ids, &(&1 in original)),
         [_ | _] = keys <- for({id, key} <- added, id in ids, uniq: true, do: key) do
      %{"authority" => "escalation", "escalation_keys" => keys}
    else
      _ -> %{}
    end
  end

  # Cancels every outstanding timer job on a task and records a
  # `:timer_cancelled` event for it. A timer cancelled with its task is a fact
  # about the task's history: the audit log should show that the escalation
  # clock stopped *because* the task was decided, not leave a reader to infer
  # it.
  #
  # `reason` is why, and it is the whole point. Oban can be told to cancel a job and cannot
  # be told why; the Pruner then deletes the row entirely. So without this, "the escalation
  # never fired" and "the escalation stopped because somebody decided at 14:07" are the same
  # absence a week later.
  #
  # Also called by the expiry and by an interrupting boundary, which end a task from inside a
  # timer's own job: `except:` names that job, which must not be cancelled while it runs, and
  # `boundaries: false` leaves the token's boundary timers to the boundary that is routing.
  @doc false
  @spec cancel_task_timers(map(), map(), atom(), Scope.t(), keyword()) :: :ok
  def cancel_task_timers(resources, task, reason, scope, opts \\ []) do
    # Cancelling the Oban jobs still depends on having their ids, because that is what a
    # cancel addresses. The ledger sweep below deliberately does NOT -- a task whose ids were
    # never persisted (the window between insert and attach) is exactly the case the ledger
    # exists to cover, and gating it on the same empty list would blind it there.
    case (task.timer_job_ids || []) -- List.wrap(opts[:except]) do
      [] ->
        :ok

      job_ids ->
        Enum.each(job_ids, &AshBpmn.Runtime.Oban.cancel_job/1)

        record_task_event(resources, task, :timer_cancelled, %{"job_ids" => job_ids}, scope)
    end

    if Keyword.get(opts, :boundaries, true),
      do: cancel_boundary_timers(resources, task, reason, scope)

    cancel_ledger_rows(resources, task, reason, scope)
  end

  # A boundary timer belongs to the token, not to the task, so its id is not in
  # `task.timer_job_ids` and it survives everything that cancellation loop does. Left armed,
  # it fires hours after the approval was decided and tries to interrupt an activity that has
  # already finished -- it would lose at the claim, but only after cancelling a completed
  # task's siblings and writing a misleading row.
  #
  # Cancelled by owner through the meta index rather than by id, which is what
  # `AshBpmn.Runtime.Oban.cancel_all/1` was built for.
  defp cancel_boundary_timers(resources, task, reason, scope) do
    if task.token_id do
      case AshBpmn.Runtime.TimerLedger.cancel_boundaries(resources, task.token_id, reason, scope) do
        {:ok, 0} ->
          :ok

        {:ok, count} ->
          record_task_event(
            resources,
            task,
            :timer_cancelled,
            %{"kind" => "boundary", "cancelled" => count},
            scope
          )
      end
    end

    :ok
  end

  defp cancel_ledger_rows(resources, task, reason, scope) do
    if resources.timer_job do
      resources.timer_job
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(task_id == ^task.id and status == :scheduled)
      |> Ash.read!(Scope.engine(scope))
      |> Enum.each(fn row ->
        # Non-bang. A losing race -- the timer fired between the read and the write -- is
        # ordinary, and failing to record a cancellation must not fail the decision that
        # caused it.
        resources.timer_job.record_cancelled(row, reason, Scope.engine(scope))
      end)
    end

    :ok
  end

  defp reload_task!(resources, task, scope) do
    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^task.id)
    |> Ash.read_one!(Scope.engine(scope))
  end

  @doc """
  Delegates a claimed task to another principal.

  The actor must hold the task (they, or one of their teams, are its assignee),
  and the delegate must be one of its candidates: for a `:user` delegate, a
  candidate row names them or one of their teams; for a `:team` delegate, a
  `:team` row names that team. A delegate the task excludes (maker-checker) is
  refused even when a candidate team would otherwise admit them. The delegate
  becomes the assignee and can complete the task, so an unchecked delegation
  would be a way around the candidate set.

  When the host's resolver implements
  `c:AshBpmn.AssignmentResolver.still_candidate/2`, both the person handing the
  task over and the delegate must still qualify. A holder who no longer does
  cannot pass the task on; `release_task/2` frees it.

  The delegation and its `:task_delegated` event are written in one
  transaction, and the UPDATE only matches a task that is still `:claimed`.
  Refusals raise `ArgumentError` (returned as `{:error, exception}`).

  Options:
    * `:to_principal` — required, `%{type: :user | :team, id: id}`. A `:user`
      delegate's teams come from `c:AshBpmn.AssignmentResolver.team_ids/2`
      (or a `:team_ids` list on this map).
    * `:actor` — required, the person delegating.
    * `:tenant` — defaults to the task's own.
  """
  @spec delegate_task!(map(), keyword()) :: map()
  def delegate_task!(task, opts) do
    task |> delegate_task(opts) |> unwrap!()
  end

  @spec delegate_task(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def delegate_task(task, opts) do
    to_principal = Keyword.fetch!(opts, :to_principal)
    actor = Keyword.fetch!(opts, :actor)
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)

    in_step(resources, task.instance_id, scope, fn ->
      task = reload_task!(resources, task, scope)

      if task.status == :claimed do
        holder = Candidacy.for_actor(actor, scope)
        ensure_holder!(task, holder)
        Standing.ensure!(resources, task, holder, user(actor), :delegate, scope)

        receiver = Candidacy.for_principal(to_principal, scope)

        unless Candidacy.candidate?(resources, task, receiver, scope) do
          raise ArgumentError,
                "the delegate #{to_principal.type} #{to_principal.id} is not a candidate " <>
                  "for task #{task.id}" <> excluded_note(task, receiver)
        end

        Standing.ensure!(
          resources,
          task,
          receiver,
          Map.take(to_principal, [:type, :id]),
          :receive,
          scope
        )
      end

      # The action's RecordDelegatedFrom change captures the outgoing assignee as
      # `delegated_from_id` — the accountability trail delegation exists for. A task that is
      # not claimed is refused by the action's own validation.
      delegated =
        resources.human_task.delegate!(
          task,
          to_principal.type,
          to_principal.id,
          Scope.engine(scope)
        )

      record_task_event(
        resources,
        delegated,
        :task_delegated,
        %{
          "from_id" => actor.id,
          "to_type" => to_principal.type,
          "to_id" => to_principal.id
        },
        scope
      )

      delegated
    end)
  rescue
    e -> {:error, e}
  end

  @doc """
  Whether `principal` is a candidate for the task who still qualifies, without acting on it.

  Answers `:ok`, or `{:error, %ArgumentError{}}` with the sentence an act would be refused
  with, or `{:error, %AshBpmn.CandidateUnchecked{}}` when it could not be checked. It
  asks what the acts ask: a candidate row names the principal (or one of their teams) and the
  task does not exclude them, and then the host's
  `c:AshBpmn.AssignmentResolver.still_candidate/2`. It does not look at the task's status or
  at who holds it. For a host that shows a task nobody can finish, or that weighs whether to
  release one (`release_task/2`).

  It does not check who is asking, and the answer says something about the principal: the
  caller decides who may ask.

  An error is not proof that an act would be refused. The principal's teams are the ones the
  host's `c:AshBpmn.AssignmentResolver.team_ids/2` names, where an act also counts the teams
  its actor carries, and somebody who holds the task may finish it after their candidate row
  was removed. So do not release a task on this answer alone.

  It opens no transaction and takes none of the engine's locks. The answer can be out of date
  by the time of an act, which asks again.

  Options:
    * `:act` — the act to ask the host about: `:claim` (the default), `:complete`,
      `:delegate` or `:receive`
    * `:tenant` — see `AshBpmn.Scope`; defaults to the task's own
  """
  @spec still_candidate(map(), %{type: :user | :team, id: Ash.UUID.t()}, keyword()) ::
          :ok | {:error, Exception.t()}
  def still_candidate(task, principal, opts \\ []) do
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)
    principal = Map.take(principal, [:type, :id])
    principals = Candidacy.for_principal(principal, scope)

    ensure_candidate!(resources, task, principals, scope)
    Standing.ensure!(resources, task, principals, principal, opts[:act] || :claim, scope)
  rescue
    e -> {:error, e}
  end

  @doc """
  Gives a claimed task back: it is `:open` again, and any of its candidates may claim it.

  For a task whose holder cannot finish it: they are away, or no longer qualify
  (`c:AshBpmn.AssignmentResolver.still_candidate/2`), so they can neither complete nor
  delegate it. It does not depend on the holder and does not ask whether the actor may
  release the task. Call it from a host action that authorizes whoever may reassign work, as
  with `withdraw_task/2`.

  The assignee, `claimed_at` and `delegated_from_id` are cleared, and a `:task_released`
  event records who held the task, who released it and why, in the same transaction. The
  candidate rows, the due date and the running timers stay as they are; a start deadline
  (`until="claimed"`) ended at the claim and is not armed again. A process's task and a
  standalone one are released alike. A task that is not claimed is refused with
  `{:error, exception}`, and so is a release without a reason.

  Options:
    * `:reason` — required, why: a text that is not blank
    * `:actor` — who released it; its id is recorded
    * `:tenant` — see `AshBpmn.Scope`; defaults to the task's own
  """
  @spec release_task!(map(), keyword()) :: map()
  def release_task!(task, opts) do
    task |> release_task(opts) |> unwrap!()
  end

  @spec release_task(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def release_task(task, opts) do
    reason = release_reason!(opts[:reason])
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(task, opts)

    in_step(resources, task.instance_id, scope, fn ->
      held = reload_task!(resources, task, scope)
      released = resources.human_task.release!(held, Scope.engine(scope))

      data = %{
        "reason" => reason,
        "released_by_id" => actor_id(opts[:actor]),
        "from_type" => held.assignee_type,
        "from_id" => held.assignee_id
      }

      record_task_event(resources, released, :task_released, data, scope)
      released
    end)
  rescue
    e -> {:error, e}
  end

  defp release_reason!(reason) do
    if is_binary(reason) and String.trim(reason) != "" do
      reason
    else
      raise ArgumentError, "release_task/2 needs a :reason, a text that is not blank"
    end
  end

  # ── Instance operations ─────────────────────────────────────────────────

  @doc """
  Cancels a running instance, and every instance its call activities started, in one step.

  `opts` may carry `:actor`, `:tenant` and `:reason`. Without a `:tenant` the instance's own
  `organization_id` is used, which is the right answer whenever the caller loaded the
  instance in the first place.

  Everything commits together or not at all, under the instance's lock: the instance marked
  `:cancelled`, its live tokens killed, its open tasks and their clocks closed, the same for
  each running descendant down the call tree, and an `:instance_cancelled` event on each. The
  event's data records who and why:

    * `"cancelled_by_id"` -- the actor's `:id`, or `nil` for an actor without one.
    * `"reason"` -- the `:reason` given, as a string, or `nil`.
    * `"cascaded_from_instance_id"` -- on a descendant only: the instance whose cancel
      reached it.

  An instance that is not `:running` is refused with `{:error, error}` and nothing changes.
  """
  @spec cancel_instance!(map(), keyword()) :: map()
  def cancel_instance!(instance, opts \\ []) do
    case cancel_instance(instance, opts) do
      {:ok, cancelled} -> cancelled
      {:error, %{__exception__: true} = exception} -> raise exception
      {:error, reason} -> raise "AshBpmn.cancel_instance! failed: #{inspect(reason)}"
    end
  end

  @spec cancel_instance(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def cancel_instance(instance, opts \\ []) do
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(instance, opts)

    data = %{
      "cancelled_by_id" => actor_id(Map.get(scope, :actor)),
      "reason" => opts[:reason] && to_string(opts[:reason])
    }

    resources
    |> Step.transaction(
      fn locked ->
        # Locks before writes, top down: see `AshBpmn.Runtime.CallTree` for the deadlock the
        # other order has against a child finishing at the same moment.
        descendants = CallTree.lock_descendants(resources, [locked], scope)

        case resources.instance.cancel(locked, rollback_on_error(scope)) do
          {:ok, cancelled} ->
            halt_instance_work(resources, locked, :instance_cancelled, scope)

            CallTree.cancel(
              resources,
              descendants,
              Map.put(data, "cascaded_from_instance_id", instance.id),
              scope
            )

            resources.process_event.create!(
              %{instance_id: instance.id, kind: :instance_cancelled, data: data},
              Scope.engine(scope)
            )

            cancelled

          # Nothing is written yet, only locks taken, so the refusal is returned rather than
          # rolled back: a cancel refused inside the caller's own transaction leaves it intact.
          {:error, error} ->
            {:refused, error}
        end
      end,
      lock: {instance.id, scope}
    )
    |> case do
      {:ok, {:refused, error}} -> {:error, error}
      result -> result
    end
  rescue
    e -> {:error, e}
  end

  # A refused transition is an answer here, not a crash: it must not abort the transaction the
  # way a failed action otherwise does, so the caller decides what to roll back.
  defp rollback_on_error(scope), do: Keyword.put(Scope.engine(scope), :rollback_on_error?, false)

  @doc false
  # Stops an instance doing anything further: every live token killed, every open task closed,
  # every clock attached to those tasks defused. The half of `cancel_instance/2` that is not
  # about the word "cancelled".
  #
  # Shared with `AshBpmn.Migration.Restart`, because a superseded instance has to stop exactly
  # as hard as a cancelled one. A parked token left behind by either is not merely untidy: the
  # correlator finds waiting tokens by signature and knows nothing about instance status, so an
  # event arriving afterwards would wake it and resume a process nobody is running any more.
  # That was found for cancellation by the one test Phase 3's exit criterion names for it, and
  # a restart that reimplemented this would have had to find it a second time.
  #
  # `reason` is what the timer ledger records, and it is a parameter rather than a constant so
  # a cancelled clock and a restarted one stay distinguishable in the ledger.
  #
  # What this deliberately does not chase is a *catch* timer, which belongs to a token rather
  # than to a task and so is not in any task's job list. It is left armed and loses when it
  # fires: `claim_waiting` admits only a `:waiting` token, and this has just killed it. That is
  # a wasted job rather than a wrong one, and chasing it would mean a second index of job ids
  # with the window that motivated `AshBpmn.Runtime.Oban.cancel_all/1` in the first place.
  @spec halt_instance_work(map(), map(), atom(), Scope.t()) :: :ok
  def halt_instance_work(resources, instance, reason, scope) do
    LiveTokens.kill(resources, instance, scope)

    open_tasks =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.Query.filter(status in [:open, :claimed])
      |> Ash.read!(Scope.engine(scope))

    Enum.each(open_tasks, fn task ->
      resources.human_task.cancel!(task, Scope.engine(scope))
      cancel_task_timers(resources, task, reason, scope)
    end)

    :ok
  end

  @doc """
  Restarts a running instance under another definition, superseding the old one.

  The answer to `AshBpmn.Migration.Classifier`'s `needs_restart` verdict. See
  `AshBpmn.Migration.Restart` for what "restart" was decided to mean, what is carried across
  and what is deliberately not.

  Returns `{:ok, %{superseded: old, successor: new, decision: record}}`.
  """
  @spec restart_instance(map(), keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate restart_instance(instance, opts \\ []), to: AshBpmn.Migration.Restart, as: :restart

  @doc """
  `restart_instance/2`, raising instead of returning `{:error, reason}`.
  """
  @spec restart_instance!(map(), keyword()) :: map()
  defdelegate restart_instance!(instance, opts \\ []),
    to: AshBpmn.Migration.Restart,
    as: :restart!

  @doc """
  Returns the open and claimed tasks the given principals are candidates for.

  Options:
    * `:principal_ids` — user ids, matched against `:user` candidate rows
    * `:team_ids` — team ids, matched against `:team` candidate rows
    * `:actor` — when `:principal_ids` is not given, the actor's id and their
      teams (`c:AshBpmn.AssignmentResolver.team_ids/2`) are used instead
    * `:tenant` — see `AshBpmn.Scope`. On a tenant-scoped install `:tenant` is
      what stops this returning another organization's work.

  A task whose recorded exclusions name any of the ids is left out. This is
  every task the principals could pick up or are working on, claimed by anyone;
  for "what may this person act on now", read the generated `HumanTask`'s
  `:awaiting_actor` action as them.
  """
  @spec my_tasks(module(), keyword()) :: [map()]
  def my_tasks(domain, opts) do
    scope = Scope.from_opts(opts)
    principals = my_tasks_principals(opts, scope)
    user_ids = Keyword.get(opts, :principal_ids) || List.wrap(principals.user_id)
    team_ids = Keyword.get(opts, :team_ids) || principals.team_ids
    all_ids = user_ids ++ team_ids

    {:ok, resources} = AshBpmn.Resources.for_domain(domain)

    # Usage rule 2: candidates are rows, and a task list is **one** indexed
    # query joined on those rows. The join is an unrelated exists over
    # `TaskCandidate` -- the candidate resource is resolved from the host's
    # domain at runtime, so the exists is built as a value rather than written
    # as a literal module in an expression.
    candidate_is_mine = %Ash.Query.Exists{
      path: [],
      resource: resources.task_candidate,
      at_path: [],
      related?: false,
      expr:
        Ash.Expr.expr(
          task_id == parent(id) and
            ((principal_type == :user and principal_id in ^user_ids) or
               (principal_type == :team and principal_id in ^team_ids))
        )
    }

    resources.human_task
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(status in [:open, :claimed])
    |> Ash.Query.filter(^candidate_is_mine)
    |> Ash.Query.filter(
      not fragment("? && ?", excluded_principal_ids, type(^all_ids, {:array, :uuid}))
    )
    |> Ash.read!(Scope.engine(scope))
  end

  # The actor stands in for the ids only when the caller named none.
  defp my_tasks_principals(opts, scope) do
    if Keyword.has_key?(opts, :principal_ids) do
      %{user_id: nil, team_ids: []}
    else
      Candidacy.for_actor(Keyword.get(opts, :actor), scope)
    end
  end

  @doc "Returns a full report of an instance (tokens, tasks, events)."
  @spec instance_report(map(), keyword()) :: %{
          instance: map(),
          tokens: [map()],
          tasks: [map()],
          events: [map()]
        }
  def instance_report(instance, opts \\ []) do
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(instance, opts)

    tokens =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.read!(Scope.engine(scope))

    tasks =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.read!(Scope.engine(scope))

    events =
      resources.process_event
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.Query.sort(recorded_at: :asc)
      |> Ash.read!(Scope.engine(scope))

    %{
      instance: instance,
      tokens: tokens,
      tasks: tasks,
      events: events
    }
  end

  @doc """
  Throws a signal: a broadcast every catch event listening for `name` will receive.

  Unlike a message, which is addressed to one waiting token by a correlation key, a signal is
  consumed by nobody and delivered to everybody. Throwing one into an empty room is not an
  error — it is the ordinary case, and a signal nothing catches is a fact that happened.

  Hosts call this directly; a signal throw node calls it through the engine. Both write a row
  through the host's audited base, so the throw *is* an event in the host's log rather than a
  message beside it — which is what makes delivery replayable and "who caught this?" a query.

  ## Options

    * `:payload` — the signal's own data. Not the subject's; a catch reads that live.
    * `:instance` — the instance throwing, when a process is. Its `trigger_depth` is
      inherited and incremented, which is what bounds a signal that starts a process that
      throws a signal.
    * `:execution_context` — for a signal a host throws from its own code, the context of the
      work throwing it (`AshBpmn.ExecutionContext`). A process's throw carries its instance's
      context instead, and this option is ignored. The instances a signal starts run in it;
      without one, their service tasks are refused.
    * `:tenant` / `:actor` — as everywhere else.

  Returns `{:error, :signals_not_installed}` when the host has not registered a signal
  resource. That is a configuration answer rather than a failure: the kind is optional, and a
  host that throws no signals carries no table for them.
  """
  @spec emit_signal(String.t(), keyword()) :: {:ok, struct()} | {:error, term()}
  def emit_signal(name, opts \\ []) when is_binary(name) do
    resources = DomainResolver.resolve!()
    instance = opts[:instance]
    scope = Scope.from_record(instance || %{}, opts)

    if resources.signal do
      resources.signal.emit(
        name,
        %{
          payload: opts[:payload] || %{},
          instance_id: instance && instance.id,
          node_id: opts[:node_id],
          # The lap counter. A host throwing a signal from its own code starts at one, because
          # its call is the first hop; a process inherits the depth it was started at.
          depth: ((instance && instance.trigger_depth) || 0) + 1,
          execution_context:
            if(instance, do: instance.execution_context, else: opts[:execution_context])
        },
        Scope.engine(scope)
      )
    else
      {:error, :signals_not_installed}
    end
  end

  @doc """
  Re-evaluates the data-driven timers of a subject's live instances after the data they read
  has changed (DESIGN.md §11.3).

  An armed timer's instant is a fact, so nothing moves when the data does. A host calls this
  from the change that moves a date, in the same transaction. Every timer whose moment is an
  expression and that is still armed (on a live task, a parked catch event or an activity's
  timer boundary) is evaluated again, against the subject as it is now and counting a duration
  from when the timer was armed:

    * a timer whose instant is unchanged is left alone;
    * a moved timer's ledger row is cancelled with reason `:rescheduled` and a new one armed
      with the same key, so a host deduplicating notices sees one firing;
    * a new instant already past follows the timer's `ifPast` rule: it fires at once marked
      late, or with `ifPast="skip"` is recorded as skipped;
    * a repeating timer keeps its repetition count and moves its remaining repetitions;
    * timers that have fired, and literal timers, are not touched;
    * each instance with a moved timer gets one `:timers_rescheduled` event listing every
      timer's key and its old and new instants.

  Returns `{:ok, count}` with the number of timers moved (zero for a subject with no live
  instances). A moment that can no longer be resolved, because the data it reads is now
  missing or of the wrong type, moves nothing on that instance and returns
  `{:error, {:timer_unresolved, details}}`, so the host's change can fail rather than leave a
  timer armed for data that no longer says so. Nor does anything move on an instance whose
  subject could not be read: `{:error, %AshBpmn.SubjectUnreadable{}}`. The timer ledger
  (`AshBpmn.Resources.TimerJob`) is required: it is what records which timers are armed.
  Without it this returns `{:error, :timer_ledger_not_installed}`.

  Options: `:actor`, `:tenant` (defaults to the subject's own `organization_id`) and
  `:domain`.
  """
  @spec reschedule_timers(struct(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def reschedule_timers(subject, opts \\ []) do
    AshBpmn.Runtime.Reschedule.run(subject, opts)
  end

  @doc "`retry_instance/2`, raising on a refusal."
  @spec retry_instance!(map(), keyword()) :: map()
  def retry_instance!(instance, opts \\ []) do
    {:ok, retried} = retry_instance(instance, opts)
    retried
  end

  @doc """
  Retries a failed instance: puts back the tokens the engine gave up on, each with a fresh
  attempt budget and a new job, and the instance to `:running`. All of it commits together.

  A step after a human task is retried with what the person decided, so a gateway there takes
  the flow it would have taken the first time.

  Returns `{:error, message}`, having changed nothing, when:

    * the instance is `:errored`: an error end event is a designed outcome, not a failure;
    * `instance` was `:failed` when the caller read it and no longer is, because somebody has
      retried it already;
    * a token stands after a human task and nothing on record says which decision sent it
      there. The step would run as if nobody had decided. This can only be so once Oban has
      pruned the token's first job, for a token that names no parent: one made before tokens
      did, or one past a join or a multi-instance activity whose flow meets the task's.
  """
  @spec retry_instance(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def retry_instance(instance, opts \\ []) do
    resources = DomainResolver.resolve!()
    scope = Scope.from_record(instance, opts)

    resources
    |> Step.transaction(&retry_locked(resources, &1, instance, scope),
      lock: {instance.id, scope}
    )
    |> case do
      {:ok, :retried} ->
        {:ok,
         resources.instance
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id == ^instance.id)
         |> Ash.read_one!(Scope.engine(scope))}

      # Refused before anything was written, so the transaction commits nothing. Rolling back
      # would take a transaction of the caller's with it.
      {:ok, {:refused, message}} ->
        {:error, message}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  # Retrying reactivates every dead token and re-enqueues it, which is right for `:failed` --
  # the engine gave up and the work is still owed. It is wrong for `:errored`: that instance
  # ended the way its diagram says it should, and its dead tokens are branches an error end
  # event killed on purpose. Resurrecting them would restart a process that already produced
  # its answer, and the answer was no.
  defp retry_locked(_resources, %{status: :errored} = instance, _read, _scope) do
    {:refused,
     "instance #{instance.id} ended at an error end event, which is a designed outcome " <>
       "rather than a failure. Retrying would restart branches the process killed on " <>
       "purpose. Start a new instance instead"}
  end

  defp retry_locked(_resources, %{status: status} = instance, %{status: :failed}, _scope)
       when status != :failed do
    {:refused,
     "instance #{instance.id} is #{status} now and no longer failed, so there is nothing to " <>
       "retry. Somebody may have retried it already"}
  end

  defp retry_locked(resources, instance, _read, scope) do
    found =
      for token <- tokens_to_retry(resources, instance, scope),
          do: {token, Reenqueue.outcome(resources, token, instance, scope)}

    case for {token, :unknown} <- found, do: token do
      [] ->
        # Back to `:running` first: an instance still saying `:failed` refuses the completion
        # its tokens are heading for.
        if instance.status == :failed do
          resources.instance.resume!(instance, Scope.engine(scope))
        end

        for {token, {:ok, outcome}} <- found do
          reactivated = resources.token.reactivate!(token, Scope.engine(scope))
          FlightView.token_moved(instance, reactivated)
          Reenqueue.insert!(reactivated, outcome, scope)
        end

        :retried

      undecided ->
        {:refused,
         "instance #{instance.id} cannot be retried, and nothing was changed: " <>
           "#{Enum.map_join(undecided, ", ", & &1.node_id)} comes after a human task, and what " <>
           "was decided there is no longer on record for this run. The step would go on as if " <>
           "nobody had decided. Start a new instance instead"}
    end
  end

  # A failed instance retries what the engine gave up on, and nothing else. Its other dead
  # tokens are branches that ended on purpose -- every branch arriving at a parallel join dies
  # there -- and reactivating those would run the join's far side a second time. The tokens the
  # engine gave up on are the ones its `:action_failed` and `:timer_unresolved` events name,
  # plus any left `:executing` by a failure from before the engine killed them.
  #
  # Any other status keeps the old behaviour: every dead token.
  defp tokens_to_retry(resources, %{status: :failed} = instance, scope) do
    given_up =
      resources.process_event
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        instance_id == ^instance.id and kind in [:action_failed, :timer_unresolved]
      )
      |> Ash.read!(Scope.engine(scope))
      |> Enum.map(& &1.token_id)
      |> Enum.reject(&is_nil/1)

    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      instance_id == ^instance.id and
        ((status == :dead and id in ^given_up) or status == :executing)
    )
    |> Ash.read!(Scope.engine(scope))
  end

  defp tokens_to_retry(resources, instance, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance.id)
    |> Ash.Query.filter(status == :dead)
    |> Ash.read!(Scope.engine(scope))
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  # An actor need not be a record. A system actor is a struct with a name and no id, and
  # `actor.id` on one raises -- which surfaced as a process that could not start at all when
  # the engine was handed one.
  defp actor_id(nil), do: nil
  defp actor_id(actor) when is_map(actor), do: Map.get(actor, :id)
  defp actor_id(_actor), do: nil

  # Which definition an instance runs is **host policy**, not engine policy -- the same
  # arrangement as who a task is for and what an action does.
  #
  # By default this is "the latest published definition for this key, in this tenant", which is
  # what a single-tenant install wants and what every existing caller gets. But a host that
  # ships baseline processes centrally and lets a tenant diverge from them needs to answer the
  # question itself: the tenant has no row for the key, and the definition it should run lives
  # somewhere this package has no business knowing about. Passing `:definition` or
  # `:definition_id` is how it says so.
  #
  # Everything downstream is unchanged: the instance pins whatever definition it was given, for
  # life, and never consults this again.
  defp resolve_definition(resources, opts, scope) do
    cond do
      definition = Keyword.get(opts, :definition) ->
        {:ok, definition}

      definition_id = Keyword.get(opts, :definition_id) ->
        case Ash.get(resources.definition, definition_id, Scope.engine(scope)) do
          {:ok, definition} -> {:ok, definition}
          {:error, _} -> {:error, "no definition with id #{inspect(definition_id)}"}
        end

      process_key = Keyword.get(opts, :process) ->
        # Read through the same scope as everything below it: a definition is tenant-scoped
        # too when the host asked for that, and reading it globally would let one organization
        # start another's process.
        published_definition(resources, process_key, Keyword.get(opts, :version), scope)

      true ->
        {:error, "start_instance requires one of :process, :definition or :definition_id"}
    end
  end

  # Unpinned: the host's loader may say which definition this key runs here (a baseline that
  # lives outside the tenant); without an answer, the latest published one in this scope.
  defp published_definition(resources, process_key, nil, scope) do
    case AshBpmn.DefinitionLoader.resolve(resources.definition, process_key, scope) do
      {:ok, definition} ->
        {:ok, definition}

      {:error, reason} ->
        {:error, "the host refused to resolve process #{process_key}: #{inspect(reason)}"}

      :default ->
        case resources.definition.latest_published!(process_key, Scope.engine(scope)) do
          [] -> {:error, "no published definition found for process: #{process_key}"}
          [definition | _] -> {:ok, definition}
        end
    end
  end

  # Published only. Retiring a version is how a modeller says "start no more of these", and a
  # pin does not overrule that; a draft has not been published to be pinned to.
  defp published_definition(resources, process_key, version, scope) do
    case resources.definition.by_key_version(process_key, version, Scope.engine(scope)) do
      {:ok, %{status: :published} = definition} ->
        {:ok, definition}

      {:ok, %{status: status}} ->
        {:error, "process #{process_key} version #{version} is #{status}, not published"}

      _ ->
        {:error, "no definition found for process: #{process_key} version #{version}"}
    end
  end

  defp advance_token_after_task(resources, task, outcome, scope) do
    token =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^task.token_id)
      |> Ash.read_one!(Scope.engine(scope))

    # The wake *is* the guard. This was a read-only `token.status == :executing` check, which
    # told you the token looked advanceable a moment ago and nothing about whether anyone else
    # was advancing it; two deliveries of the same completion both passed it. `claim_waiting`
    # re-reads the row inside the transaction and admits exactly one winner, so a redelivery
    # loses here rather than routing the token twice.
    #
    # `rollback_on_error?: false` because losing is ordinary here and this runs inside the
    # completion's step: a failed action otherwise rolls the whole transaction back, the
    # task's completion with it.
    with true <- !is_nil(task.instance_id),
         {:ok, token} <-
           resources.token.claim_waiting(
             token,
             Keyword.put(Scope.engine(scope), :rollback_on_error?, false)
           ) do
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
        :single ->
          case flow_after_task(resources, instance, token, graph, task, to_string(outcome), scope) do
            {:ok, flow} -> follow_flow(resources, instance, token, graph, flow, outcome, scope)
            {:none, message} -> raise message
            :no_outgoing -> :ok
          end

        {:waiting, remaining} ->
          consume_token!(resources, instance, token, scope)
          MultiInstance.wait_for_rest(resources, token, remaining, scope)

        :last ->
          join_tasks(resources, instance, token, graph, task, scope)
      end
    else
      # Either the task is not part of a process instance -- standalone approvals use the same
      # task table -- or someone else already woke this token. Both are ordinary, and neither
      # is this caller's to fix.
      _ -> :ok
    end
  end

  # The last element of a multi-instance task: one token goes on, with what all of them decided.
  #
  # With no flow for that, a completion is refused, as it is for a single task -- unless the
  # elements ended differently. Refusing then would let nobody finish the last task except by
  # agreeing with the others, so the decision stands and the instance fails at the task.
  defp join_tasks(resources, instance, token, graph, task, scope) do
    decided = MultiInstance.outcomes(resources, token, scope)

    case flow_after_task(resources, instance, token, graph, task, decided.own, scope) do
      {:ok, flow} ->
        consume_token!(resources, instance, token, scope)

        MultiInstance.carry_on(resources, graph, instance, token, [flow["to"]], scope, %{
          "task_outcome" => decided.onward
        })

      {:none, message} when length(decided.all) == 1 ->
        raise message

      {:none, message} ->
        GiveUp.write!(
          resources,
          instance,
          token,
          "#{message}; its elements ended differently: #{Enum.join(decided.all, ", ")}",
          scope,
          %{"reason" => "no_flow_selected"}
        )

      :no_outgoing ->
        :ok
    end
  end

  # Routing after a human task. The subject is loaded rather than left nil so a
  # post-approval gateway can route on the record as well as on the outcome --
  # `subject.amount > 50000 and task.outcome = "approved"` is the shape every approval
  # chain reaches for eventually.
  #
  # Through `AshBpmn.Runtime.Routing`, the same router the interpreter's gateways use.
  # This path had its own evaluator, and it was wrong in three ways that only showed up in
  # production shapes: `_ -> false` collapsed FEEL null *and* engine errors into "branch
  # not taken", so a condition that could not answer silently picked a branch and no
  # `:condition_null` was ever recorded after a human task; the declared `default=` was
  # looked up against flows read straight out of `Map.values(graph["flows"])`, which carry
  # no `"id"`, so it never matched anything; and the last resort was `List.first(flows)`,
  # which is the engine choosing a branch the diagram did not.
  defp flow_after_task(resources, instance, token, graph, task, outcome, scope) do
    expr_ctx = %{
      "task" => %{"outcome" => outcome},
      # The task's own node declares what its outgoing conditions need loaded, exactly as
      # it would for any other transition. Routing after a human task used to read a
      # starved subject here while the same node's entry read a loaded one.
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
      {:error, reason} ->
        # Not survivable by guessing: an expression that failed to evaluate is not a `false`.
        raise "routing from #{task.node_id} after task completion failed: #{reason}"

      {:ok, %{flow: nil, outgoing: []}} ->
        # A task with no outgoing flow is a modelling shape the compiler allows on an end
        # path; nothing to advance to, and nothing wrong.
        :no_outgoing

      {:ok, %{flow: nil, nulls: nulls}} ->
        record_null_conditions(resources, task, nulls, scope)

        {:none,
         "no outgoing flow selected from #{task.node_id} after task completion" <>
           Routing.null_summary(nulls)}

      {:ok, %{flow: flow, nulls: nulls}} ->
        record_null_conditions(resources, task, nulls, scope)
        {:ok, flow}
    end
  end

  # Null-valued conditions are recorded on this path too, which they never were before. A
  # condition that is silently never true looks exactly like one that is legitimately false,
  # and is the worse bug of the two.
  defp record_null_conditions(_resources, _task, [], _scope), do: :ok

  defp record_null_conditions(resources, task, nulls, scope) do
    Enum.each(nulls, fn flow ->
      record_task_event(
        resources,
        task,
        :condition_null,
        %{
          "flow_id" => flow["id"],
          "expression" => AshBpmn.Feel.print(flow["condition"])
        },
        scope
      )
    end)
  end

  # A parallel join after a task is entered like any other node: the token goes to the join
  # and the join's own advance decides whether it fires, under the instance lock, by the same
  # rule as every other arrival (see `AshBpmn.Runtime.AdvanceWorker`). This path used to judge
  # the join itself, by a weaker rule of its own.
  defp follow_flow(resources, instance, token, graph, flow, outcome, scope) do
    next_node_id = flow["to"]

    if graph["nodes"][next_node_id] do
      consume_token!(resources, instance, token, scope)

      new_token =
        resources.token.create!(
          %{
            instance_id: instance.id,
            node_id: next_node_id,
            status: :active,
            # The task's own token. The outcome travels to the next node in the job and nowhere
            # else, so this is how the sweep finds it again for a job that was lost.
            parent_token_id: token.id,
            # The routing the token carried into the task carries on past it, as it does past
            # every other node: a value promoted before an approval is read after it.
            routing: token.routing || %{}
          },
          Scope.engine(scope)
        )

      FlightView.token_moved(instance, new_token)

      Oban.insert(
        AshBpmn.Runtime.AdvanceWorker,
        Scope.to_job_args(scope, %{
          "instance_id" => instance.id,
          "token_id" => new_token.id,
          "node_id" => next_node_id,
          "task_outcome" => outcome && to_string(outcome)
        })
      )
    end
  end

  # Consumes a token through its own action, which is the only way the claim/consume state
  # machine means anything.
  #
  # This was raw `update_all` SQL for a long time, with a comment blaming Ash's
  # change-before-validation ordering for making `StatusIsExecuting` unusable here. That
  # justification had gone stale: the validation reads `changeset.data.status` (token.ex, and
  # the comment there explains why -- `get_attribute/2` would return the value the action is
  # about to write and make the guard self-satisfying), so it sees `:executing` correctly.
  #
  # What the SQL cost, every time this ran: no audit row, no notifier, no tenant predicate on
  # the update, and a `{1, _} = ` match that raised a bare `MatchError` when the row was not in
  # the state it assumed. The timer worker's expiry path already used the action, so the two
  # completion paths disagreed about whether consuming a token was an auditable event.
  defp consume_token!(resources, instance, token, scope) do
    consumed = resources.token.consume!(token, Scope.engine(scope))
    FlightView.token_moved(instance, consumed)
  end
end
