# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.AdvanceWorker do
  @moduledoc """
  Oban worker that advances a process token to the next node.

  Job args: `%{"instance_id" => id, "token_id" => id, "node_id" => binary}`

  Steps:
    1. Load instance + token. No live token is a redelivery: skip.
    2. Claim token (compare-and-set on status and attempt count). Losing it to another worker
       ends the job; any other error fails it, and Oban retries a token that is as it was
    3. Dispatch node execution via Interpreter -- the host's work, outside any transaction
    4. Apply effects (create tokens, events, enqueue jobs, etc.) as one
       `AshBpmn.Runtime.Step`: one transaction, under the instance's row lock, and only while
       this job's claim is still the token's current one
    5. On a failure in 3 or 4 -- 4 having rolled back whole -- hand the claim back so Oban's
       retry can take it again, or, once the attempts are spent, kill the token and mark the
       instance `:failed`
    6. A retry that finds its token still `:executing` is resuming after a crash: it takes the
       claim back once it is older than `AshBpmn.Config.claim_timeout/0`, and snoozes until then
  """

  use Oban.Worker, max_attempts: 10

  require Ash.Query

  alias AshBpmn.Config
  alias AshBpmn.FlightView
  alias AshBpmn.Resources.Token
  alias AshBpmn.Runtime.{DomainResolver, Interpreter, Step, TimerLedger}
  alias AshBpmn.Scope

  def queue, do: Config.queue()

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    instance_id = args["instance_id"]
    node_id = args["node_id"]

    scope = Scope.from_job(args, :advance)
    resources = DomainResolver.resolve!(scope.domain)

    # Nobody is waiting on this: the request that enqueued the job returned long
    # ago. The tenant and the domain travelled in the args because there is
    # nothing else left to read them from, and the actor is a named system actor
    # rather than nil so the trail says "the advance worker did this" instead of
    # saying nothing.

    # 1. Load instance and token
    instance =
      resources.instance
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^instance_id)
      |> Ash.read_one!(Scope.engine(scope))

    # The token to advance, by id when the id names a live one and by position otherwise.
    #
    # This used to look by instance+node+status only, on the stated grounds that the
    # `token_id` in job args may name the parent that was just consumed. That was true of
    # every job the engine emitted, because a node held one token -- and it stopped being true
    # with multi-instance, where N tokens sit at the same node and a position lookup finds all
    # of them and raises. Preferring the id when it resolves keeps the old behaviour exactly
    # where it was right and makes a fan-out addressable.
    #
    # Nil is an ordinary answer, not an error: the token moved on, or was killed, or the job is
    # a redelivery of one that already ran. It used to fall through to `token.status` and crash
    # every retry of a job whose node had failed, which is how a failed service task wedged its
    # instance `:running` forever.
    case instance && resolve_token(resources, args["token_id"], instance_id, node_id, scope) do
      %{status: :active} = token ->
        claim_and_run(resources, job, instance, token, scope)

      %{status: :executing} = token ->
        resume_executing(resources, job, instance, token, scope)

      _ ->
        {:ok, :skipped}
    end
  end

  # ── Claim and run ─────────────────────────────────────────────────────────

  defp claim_and_run(resources, job, instance, token, scope) do
    # 2. Claim token
    case resources.token.claim(token, Scope.engine(scope)) do
      {:ok, claimed_token} ->
        # The claim is movement too — a token visibly "in progress" between
        # arriving at a node and finishing there.
        FlightView.token_moved(instance, claimed_token)

        # The budget is spent before this attempt starts -- a re-claim after a crash
        # increments it without a failure having been handled. Same ending as a failure on
        # the last attempt.
        if claimed_token.attempts > Config.max_attempts() do
          mark_instance_failed(
            resources,
            instance,
            claimed_token,
            claimed_token.node_id,
            "attempts exhausted before the node ran",
            scope
          )
        else
          run_node(resources, job, instance, claimed_token, scope)
        end

      {:error, error} ->
        not_claimed(resources, error)
    end
  end

  # A token somebody else moved is theirs, and this job has nothing left to do. Anything else
  # -- a statement the database ended, a policy of the host's, a connection lost -- says nothing
  # about the token, so the job fails and Oban runs it again. Completing it, as this once did,
  # left an `:active` token that nothing carried.
  #
  # The two are told apart by the type of the error, not by looking at the row again: a
  # connection lost after the claim committed would show a token claimed by somebody, and that
  # somebody is this job.
  defp not_claimed(resources, error) do
    if Token.StatusChanged.lost?(error, resources.token),
      do: {:ok, :lost_race},
      else: {:error, error}
  end

  defp run_node(resources, job, instance, token, scope) do
    node_id = token.node_id

    # 3. Load graph and dispatch
    # Through the loader seam, not directly: an instance's definition does not
    # necessarily live in the instance's tenant. See `AshBpmn.DefinitionLoader`.
    definition =
      AshBpmn.DefinitionLoader.load!(
        resources.definition,
        instance.definition_id,
        instance,
        scope
      )

    graph = definition.graph
    node = graph["nodes"][node_id]
    # Check if this is a parallel join — handle join semantics here
    join_info = graph["joins"][node_id]

    cond do
      is_nil(node) ->
        node_failed(
          resources,
          job,
          instance,
          token,
          {:error, "node #{node_id} not found in graph"},
          scope
        )

      join_info && node["type"] == "parallelGateway" ->
        resources
        |> step(token, scope, fn locked ->
          handle_parallel_join(resources, graph, locked, token, node_id, join_info, scope)
        end)
        |> step_result(resources, job, instance, token, scope)

      true ->
        ctx =
          instance
          |> build_context(token, scope, job.args["task_outcome"], node["load"])
          |> with_decisions(resources, node, scope)

        case dispatch(graph, node_id, node, ctx) do
          {:ok, effects} ->
            resources
            |> step(token, scope, fn locked ->
              apply_effects(resources, effects, %{ctx | instance: locked}, graph)
              :advanced
            end)
            |> step_result(resources, job, instance, token, scope)

          failure ->
            node_failed(resources, job, instance, token, failure, scope)
        end
    end
  end

  # The node's own work. Dispatch is the interpreter deciding what to do -- the host action a
  # service task calls runs here -- and it writes nothing of the engine's, so it runs outside
  # the step's transaction: a long host call holds no lock, and a rollback never pretends to
  # undo what the host already did.
  defp dispatch(graph, node_id, node, ctx) do
    Interpreter.dispatch(graph, node_id, node, ctx)
  rescue
    e -> {:raised, e, __STACKTRACE__}
  end

  # The node's writes, as one `AshBpmn.Runtime.Step`. It locks the instance, re-reads the
  # token under a row lock, and goes ahead only if this job's claim is still the token's
  # current one: same status, same attempt count. A worker that was merely slow -- its claim
  # outlived `claim_timeout`, a retry or the sweep took the token back and another job claimed
  # it -- finds a different attempt count here and writes nothing, so a slow worker can run its
  # host action twice but can never advance the token twice.
  #
  # A failure anywhere in `fun` rolls the whole step back -- the effects applied so far, the
  # jobs inserted, the events recorded -- which leaves the token exactly as this job claimed
  # it. That is what lets a failure applying effects be handled like a failure in the node,
  # where it used to be left to propagate because it might have written half the node.
  defp step(resources, token, scope, fun) do
    Step.transaction(
      resources,
      fn locked ->
        verify_claim(resources, token, scope)
        fun.(locked)
      end,
      lock: {token.instance_id, scope}
    )
  rescue
    e -> {:raised, e, __STACKTRACE__}
  end

  defp verify_claim(resources, token, scope) do
    current =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^token.id)
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one!(Scope.engine(scope))

    unless current && current.status == :executing && current.attempts == token.attempts do
      Step.rollback(resources, :claim_lost)
    end
  end

  defp step_result({:ok, result}, _resources, _job, _instance, _token, _scope), do: {:ok, result}

  defp step_result({:error, :claim_lost}, _resources, _job, _instance, _token, _scope),
    do: {:ok, :claim_lost}

  defp step_result({:error, :instance_gone}, _resources, _job, _instance, _token, _scope),
    do: {:ok, :skipped}

  defp step_result({:error, reason}, resources, job, instance, token, scope),
    do: node_failed(resources, job, instance, token, {:error, reason}, scope)

  defp step_result({:raised, _, _} = failure, resources, job, instance, token, scope),
    do: node_failed(resources, job, instance, token, failure, scope)

  # 5. A node failed: hand the claim back for Oban's retry, or -- on the last attempt the
  # engine or Oban will make -- give up the way the docs say: the token dead, the instance
  # `:failed`, an `:action_failed` event naming the node and the error.
  #
  # Re-read rather than trusted, because the node may have run for a while: a cancel that
  # killed the token meanwhile wins, and so does another job's claim -- a different attempt
  # count is somebody else's claim, recovered and re-taken while this job ran, and handing it
  # back would pull the token out from under the job now running it. Either way the failure is
  # only passed on.
  #
  # An unhandled business error gives up on the first attempt. It is an answer, not a fault, so
  # a retry would ask the same question and get the same answer; the instance fails at the task
  # the way Camunda raises an incident there, and `AshBpmn.retry_instance/2` asks again once
  # somebody has changed what the answer depends on.
  defp node_failed(resources, job, instance, token, failure, scope) do
    current = reload_token(resources, token, scope)

    cond do
      is_nil(current) or current.status != :executing or current.attempts != token.attempts ->
        pass_on(failure)

      # An incident (an `ash:schedule` moment that cannot be resolved, say): the same data gives
      # the same answer, so it is not retried. The instance fails at the node, with an event of
      # the incident's own kind naming what could not be done and why.
      match?({:error, {:incident, _, _, _}}, failure) ->
        {:error, {:incident, kind, message, data}} = failure

        mark_instance_failed(
          resources,
          instance,
          current,
          current.node_id,
          message,
          scope,
          %{"reason" => to_string(kind), :also => {kind, data}}
        )

      match?({:error, {:bpmn_error, _, _}}, failure) ->
        {:error, {:bpmn_error, code, _details}} = failure

        mark_instance_failed(
          resources,
          instance,
          current,
          current.node_id,
          describe_failure(failure),
          scope,
          %{"reason" => "unhandled_error", "error_code" => code}
        )

      exhausted?(current, job) ->
        mark_instance_failed(
          resources,
          instance,
          current,
          current.node_id,
          describe_failure(failure),
          scope
        )

      true ->
        case resources.token.release(current, Scope.engine(scope)) do
          {:ok, released} -> FlightView.token_moved(instance, released)
          {:error, _} -> :lost_race
        end

        pass_on(failure)
    end
  end

  # The engine's budget (`Config.max_attempts/0`, counted on the token by every claim) or
  # Oban's (the job's own `max_attempts`), whichever runs out first. Oban's matters as much as
  # the engine's: a job Oban discards with the token handed back leaves an `:active` token
  # nothing will ever run.
  defp exhausted?(token, %Oban.Job{attempt: attempt, max_attempts: max_attempts}) do
    token.attempts >= Config.max_attempts() or
      (is_integer(attempt) and is_integer(max_attempts) and attempt >= max_attempts)
  end

  defp pass_on({:error, reason}), do: {:error, reason}
  defp pass_on({:raised, e, stacktrace}), do: reraise(e, stacktrace)

  defp describe_failure({:error, {:bpmn_error, code, _details}}),
    do: "unhandled BPMN error '#{code}': no error boundary on this activity catches it"

  defp describe_failure({:error, reason}) when is_binary(reason), do: reason
  defp describe_failure({:error, %{__exception__: true} = e}), do: Exception.message(e)
  defp describe_failure({:error, reason}), do: inspect(reason)
  defp describe_failure({:raised, e, _stacktrace}), do: Exception.message(e)

  # 6. A retry finding its token still `:executing`: the job that held the claim died
  # mid-node, so nothing will ever hand it back.
  #
  # Only a retry (`attempt > 1`) may take it, because only a retry can be the job that left
  # it. A first attempt finding the token `:executing` is a duplicate of a job that is running
  # right now, and taking the claim from it would run the node twice. Even a retry waits until
  # the claim is older than `Config.claim_timeout/0`, which is what keeps a duplicate that
  # happens to be a retry from cutting into a long node that is still running.
  defp resume_executing(resources, %Oban.Job{attempt: attempt} = job, instance, token, scope)
       when is_integer(attempt) and attempt > 1 do
    remaining = Config.claim_timeout() - claim_age(token)

    if remaining > 0 do
      {:snooze, remaining}
    else
      case resources.token.release(token, Scope.engine(scope)) do
        {:ok, released} -> claim_and_run(resources, job, instance, released, scope)
        {:error, error} -> not_claimed(resources, error)
      end
    end
  end

  defp resume_executing(_resources, _job, _instance, _token, _scope), do: {:ok, :skipped}

  # Seconds since the claim. `updated_at` is the claim's timestamp because the claim is the
  # last write a token in `:executing` receives.
  defp claim_age(%{updated_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :second)

  defp claim_age(%{updated_at: %NaiveDateTime{} = at}),
    do: NaiveDateTime.diff(NaiveDateTime.utc_now(), at, :second)

  defp reload_token(resources, token, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^token.id)
    |> Ash.read_one!(Scope.engine(scope))
  end

  # ── Parallel join handling ──────────────────────────────────────────────

  # A join fires once, when nothing that could still reach it is left upstream.
  #
  # The arriving token dies at the join and its arrival is recorded as a `:node_entered` event
  # carrying `"join" => "arrived"`. The join fires -- one fresh token past it, and a
  # `:node_completed` event naming the arrivals it used -- when no live token stands anywhere
  # it could still arrive from: on any node with a path to the join that does not pass through
  # the join itself, on a boundary event of such a node, at the join itself with its own advance
  # still to run, or at another join upstream that is holding arrivals of its own.
  #
  # This used to look only at the join's *immediate* source nodes, and only for `:active` and
  # `:executing` tokens. A branch two nodes long, or one parked on a user task or a receive task
  # one node back, looked as if it would never arrive: the join fired at the first arrival and
  # fired again when the branch did, and the node past it ran twice. It also counted every dead
  # token the join had ever seen, so a join inside a loop counted the previous pass's arrivals
  # as this pass's.
  #
  # When every incoming flow has had a branch arrive, nothing upstream is left and this is the
  # BPMN parallel join. When an upstream exclusive gateway or a boundary event took a branch
  # somewhere else, it is the inclusive-join rule the engine has always applied in that case
  # (see DESIGN.md): the join stops waiting for a branch that can no longer come. Because a
  # branch can be taken elsewhere *after* its sibling arrived, `release_stranded_joins/4` asks
  # the same question at the end of every other step.
  defp handle_parallel_join(resources, graph, instance, token, join_node_id, _join_info, scope) do
    killed = resources.token.kill!(token, Scope.engine(scope))
    FlightView.token_moved(instance, killed)

    resources.process_event.create!(
      %{
        instance_id: instance.id,
        token_id: token.id,
        node_id: join_node_id,
        kind: :node_entered,
        data: %{"join" => "arrived"}
      },
      Scope.engine(scope)
    )

    # A join in an instance that is not running waits. A `:failed` instance's failed branch is
    # dead until `AshBpmn.retry_instance/2` brings it back, and firing now would count it as a
    # branch that will never come.
    if instance.status == :running do
      pending = pending_arrivals(resources, graph, instance, scope)

      if still_arriving?(graph, join_node_id, live_tokens(resources, instance, scope), pending) do
        :waiting_for_siblings
      else
        fire_join(
          resources,
          graph,
          instance,
          join_node_id,
          Map.get(pending, join_node_id, []),
          scope
        )
      end
    else
      :waiting_for_siblings
    end
  end

  # The other half of the join rule: a step that took a branch somewhere the join cannot be
  # reached from -- an exclusive gateway choosing the other path, a boundary event leading to
  # an end, a branch reaching its own end event -- may be what a waiting join was waiting for.
  # Nothing would ever arrive to ask again, so every step asks on the join's behalf.
  #
  # Repeated until nothing fires, because a join that fires puts a live token in front of any
  # join further on, and a join still holding arrivals counts as a branch on its way to the
  # joins after it.
  defp release_stranded_joins(resources, graph, instance, scope) do
    if instance.status == :running and join_ids(graph) != [] do
      pending = pending_arrivals(resources, graph, instance, scope)
      live = live_tokens(resources, instance, scope)

      stranded =
        pending
        |> Map.keys()
        |> Enum.sort()
        |> Enum.find(&(not still_arriving?(graph, &1, live, pending)))

      if stranded do
        fire_join(resources, graph, instance, stranded, Map.fetch!(pending, stranded), scope)
        release_stranded_joins(resources, graph, instance, scope)
      end
    end

    :ok
  end

  defp join_ids(graph) do
    nodes = graph["nodes"] || %{}

    (graph["joins"] || %{})
    |> Map.keys()
    |> Enum.filter(&(get_in(nodes, [&1, "type"]) == "parallelGateway"))
  end

  defp live_tokens(resources, instance, scope) do
    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance.id and status in [:active, :executing, :waiting])
    |> Ash.read!(Scope.engine(scope))
  end

  # Arrivals a join has recorded and not yet used, by join: `%{join_id => [token_id]}`.
  #
  # Read from the process events rather than from the dead tokens at the join, because a dead
  # token says that a branch arrived and not whether the join has already fired for it.
  # Arrivals recorded before arrivals carried `"join" => "arrived"` are not counted: those
  # joins fired, or waited, under the rule they were recorded under.
  defp pending_arrivals(resources, graph, instance, scope) do
    case join_ids(graph) do
      [] ->
        %{}

      joins ->
        events =
          resources.process_event
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(
            instance_id == ^instance.id and node_id in ^joins and
              kind in [:node_entered, :node_completed]
          )
          |> Ash.read!(Scope.engine(scope))

        used =
          events
          |> Enum.filter(&(&1.kind == :node_completed))
          |> Enum.flat_map(&List.wrap((&1.data || %{})["arrived_token_ids"]))
          |> MapSet.new()

        events
        |> Enum.filter(&(&1.kind == :node_entered and (&1.data || %{})["join"] == "arrived"))
        |> Enum.reject(&MapSet.member?(used, &1.token_id))
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.group_by(& &1.node_id, & &1.token_id)
    end
  end

  defp still_arriving?(graph, join_node_id, live_tokens, pending) do
    upstream = upstream_of(graph, join_node_id)

    Enum.any?(live_tokens, &(&1.node_id == join_node_id or MapSet.member?(upstream, &1.node_id))) or
      Enum.any?(Map.keys(pending), &(&1 != join_node_id and MapSet.member?(upstream, &1)))
  end

  # Every node with a path to `join_node_id` that does not pass through it: the sequence flows
  # walked backwards, plus the edge from an activity to each boundary event attached to it,
  # since a token parked on the activity can leave by the boundary.
  defp upstream_of(graph, join_node_id) do
    predecessors =
      (graph["flows"] || %{})
      |> Map.values()
      |> Enum.group_by(& &1["to"], & &1["from"])

    attached =
      for {id, node} <- graph["nodes"] || %{}, is_binary(node["attached_to"]), into: %{} do
        {id, node["attached_to"]}
      end

    walk_upstream(
      [join_node_id],
      MapSet.new(),
      &(Map.get(predecessors, &1, []) ++ List.wrap(Map.get(attached, &1))),
      join_node_id
    )
  end

  defp walk_upstream([], seen, _preds, _join), do: seen

  defp walk_upstream([node | rest], seen, preds, join) do
    new =
      node
      |> preds.()
      |> Enum.reject(&(&1 == join or MapSet.member?(seen, &1)))
      |> Enum.uniq()

    walk_upstream(new ++ rest, Enum.into(new, seen), preds, join)
  end

  defp fire_join(resources, graph, instance, join_node_id, arrived_token_ids, scope) do
    resources.process_event.create!(
      %{
        instance_id: instance.id,
        node_id: join_node_id,
        kind: :node_completed,
        data: %{"join" => "fired", "arrived_token_ids" => arrived_token_ids}
      },
      Scope.engine(scope)
    )

    advance_from_join(resources, graph, instance, join_node_id, scope)
  end

  # The token past the join is minted `:active` and given an advance job of its own, in the
  # same step as the arrival that released it.
  #
  # It used to be claimed and its node dispatched inline, in the arriving branch's job. That put
  # a host action inside the join's transaction, and made a failure there the arriving
  # branch's problem -- whose token the join had already killed, so a retry of this job could
  # only skip. As its own job, the node past the join retries and gives up exactly as every
  # other node does.
  defp advance_from_join(resources, graph, instance, join_node_id, scope) do
    outgoing =
      graph["flows"]
      |> Map.values()
      |> Enum.filter(fn flow -> flow["from"] == join_node_id end)

    case outgoing do
      [flow | _] ->
        next_node_id = flow["to"]

        new_token =
          resources.token.create!(
            %{
              instance_id: instance.id,
              node_id: next_node_id,
              status: :active
            },
            Scope.engine(scope)
          )

        FlightView.token_moved(instance, new_token)

        AshBpmn.Runtime.Oban.insert(
          __MODULE__,
          Scope.to_job_args(scope, %{
            "instance_id" => instance.id,
            "token_id" => new_token.id,
            "node_id" => next_node_id
          })
        )

        :joined

      [] ->
        :joined_no_outgoing
    end
  end

  # `:executing` is admitted by id and only by id. By id it is this job's own token, left
  # mid-flight by an earlier attempt that died, and `resume_executing/5` decides whether it may
  # be taken back. By position it could be any token at the node, held by any job.
  defp resolve_token(resources, token_id, instance_id, node_id, scope) do
    by_id =
      token_id &&
        resources.token
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(
          id == ^token_id and status in [:active, :executing] and node_id == ^node_id
        )
        |> Ash.read_one!(Scope.engine(scope))

    by_id ||
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        instance_id == ^instance_id and node_id == ^node_id and status == :active
      )
      |> Ash.read!(Scope.engine(scope))
      |> case do
        [token] ->
          token

        [] ->
          nil

        many ->
          # Several live tokens at one node and nothing in the job naming which. That is a
          # fan-out whose job lost its id, and guessing would advance an arbitrary instance
          # twice while leaving another untouched.
          raise "#{length(many)} active tokens at #{node_id} and no token_id in the job args"
      end
  end

  # ── Context building ───────────────────────────────────────────────────

  defp build_context(instance, token, scope, task_outcome, load) do
    subject = load_subject(instance, scope, load)

    assigns =
      if task_outcome do
        %{"task" => %{"outcome" => task_outcome}}
      else
        %{}
      end

    %{
      instance: instance,
      token: token,
      subject: subject,
      assigns: assigns,
      scope: scope,
      # The tenant travelled in the job args and the instance also knows its own;
      # either way anything the ctx hands to a resolver or invoker must see it.
      tenant: scope.tenant || Map.get(instance, :organization_id),
      # A job has nobody behind it: the scope carries the named system actor the
      # engine acts as, and nothing else. Read it off the scope so the ctx can
      # never promise an actor the job does not have.
      actor: Map.get(scope, :actor)
    }
  end

  defp load_subject(instance, scope, load),
    do: AshBpmn.Subject.load(instance, scope, load || [])

  # Who decided each completed task in this instance, keyed by node id, for the resolver a user
  # task's candidates and exclusions are resolved by: `<ash:exclusion who="decided_by:Review_1"/>`
  # is answered from it, so a second review can leave out whoever made the first. Read here, once,
  # when the task is created -- never in a policy -- and only for a user task, the one node that
  # asks. A node decided more than once (a loop) answers with its latest decision.
  defp with_decisions(ctx, resources, %{"type" => "userTask"}, scope) do
    decisions =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^ctx.instance.id and status == :completed)
      |> Ash.Query.sort(updated_at: :asc, id: :asc)
      |> Ash.read!(Scope.engine(scope))
      |> Map.new(fn task ->
        {task.node_id,
         %{task_id: task.id, decided_by_id: task.decided_by_id, outcome: task.outcome}}
      end)

    Map.put(ctx, :decisions, decisions)
  end

  defp with_decisions(ctx, _resources, _node, _scope), do: Map.put(ctx, :decisions, %{})

  # ── Effect application ───────────────────────────────────────────────────

  defp apply_effects(resources, effects, ctx, graph) do
    scope = ctx[:scope]

    # Phase 1: create tokens and tasks first, so later effects can reference
    # the ids the data layer assigned them.
    new_token_map =
      effects
      |> Enum.flat_map(fn
        {:tokens, token_attrs_list} ->
          Enum.map(token_attrs_list, fn attrs ->
            attrs = Map.put_new(attrs, :parent_token_id, ctx[:token].id)
            token = resources.token.create!(attrs, Scope.engine(scope))
            FlightView.token_moved(ctx[:instance], token)
            {attrs[:node_id], token.id}
          end)

        _ ->
          []
      end)
      |> Map.new()

    task_id_map =
      effects
      |> Enum.flat_map(fn
        {:tasks, task_specs} ->
          Enum.map(task_specs, fn {task_ref, attrs} ->
            task = resources.human_task.create!(attrs, Scope.engine(scope))
            {task_ref, task.id}
          end)

        _ ->
          []
      end)
      |> Map.new()

    # Phase 2: Apply remaining effects
    Enum.each(effects, fn
      {:consume_token, true} ->
        consumed = resources.token.consume!(ctx[:token], Scope.engine(scope))
        FlightView.token_moved(ctx[:instance], consumed)

      {:park_token, attrs} when is_map(attrs) ->
        # Was a no-op, which left the token `:executing` -- indistinguishable from a token
        # whose job is running or lost, and therefore invisible to any recovery that tells
        # those apart.
        parked = resources.token.park!(ctx[:token], attrs, Scope.engine(scope))
        FlightView.token_moved(ctx[:instance], parked)

      {:tokens, _token_attrs_list} ->
        # Already handled in phase 1
        :ok

      {:events, event_attrs_list} ->
        Enum.each(event_attrs_list, fn attrs ->
          resources.process_event.create!(with_task_id(attrs, task_id_map), Scope.engine(scope))
        end)

      {:jobs, job_list} ->
        Enum.each(job_list, fn {worker, args, opts} ->
          # If this is an advance job, patch token_id to the new token
          args =
            if node_id = args["node_id"] do
              case Map.get(new_token_map, node_id) do
                nil -> args
                new_id -> Map.put(args, "token_id", new_id)
              end
            else
              args
            end

          insert_job(resources, worker, args, opts, scope)
        end)

      {:error_instance, {outcome, error}} ->
        killed = kill_live_tokens(resources, ctx, scope)

        record_event(resources, ctx, :instance_errored, %{
          "outcome" => outcome,
          "error_ref" => error["ref"],
          "error_code" => error["code"],
          "error_name" => error["name"],
          "errored_by_node_id" => ctx[:token] && ctx[:token].node_id,
          "tokens_killed" => length(killed),
          "killed_node_ids" => Enum.map(killed, & &1.node_id)
        })

        resources.instance.mark_errored!(
          ctx[:instance],
          %{outcome: to_outcome(outcome)},
          Scope.engine(scope)
        )

        throw_to_parent(resources, ctx[:instance], outcome, error, scope)

      {:emit_signal, %{name: name} = spec} ->
        # Through the facade, so a throw and a host call take the same path -- including the
        # depth inheritance, which is what stops a signal that starts a process that throws a
        # signal going round forever.
        case AshBpmn.emit_signal(name,
               instance: ctx[:instance],
               node_id: spec.node_id,
               actor: Map.get(scope, :actor),
               tenant: Map.get(scope, :tenant)
             ) do
          {:ok, _signal} ->
            :ok

          {:error, :signals_not_installed} ->
            # A published diagram throws a signal and the host has no signal resource. The
            # process is not wrong and neither is the host -- they disagree about what is
            # installed -- so the throw is recorded as having gone nowhere rather than
            # failing an instance that would fail again on every retry.
            record_event(resources, ctx, :signal_not_delivered, %{
              "signal_name" => name,
              "reason" => "signals_not_installed"
            })

          {:error, reason} ->
            raise "signal throw #{spec.node_id} failed: #{inspect(reason)}"
        end

      {:start_child, spec} ->
        start_child_instance(resources, ctx, spec, scope)

      {:multi_instance_fan, token_attrs} ->
        # Created and enqueued together, so each job names the token it is for. Everything
        # else in this module can key a job by node id because a node holds one token; a
        # fan-out is the one place that is not true.
        # Every token first, then every job. The two loops are not interchangeable: the join
        # asks whether any siblings are still live, so an instance that starts before its
        # siblings exist sees none, joins immediately, and carries the branch on while the
        # rest of the fan-out is still being created. The step's transaction and the
        # instance lock now close that window -- no job runs before the whole fan-out has
        # committed -- but the order is kept, so the fan is right even read on its own.
        tokens =
          Enum.map(token_attrs, fn attrs ->
            {attrs, resources.token.create!(attrs, Scope.engine(scope))}
          end)

        Enum.each(tokens, fn {attrs, token} ->
          FlightView.token_moved(ctx[:instance], token)

          AshBpmn.Runtime.Oban.insert(
            AshBpmn.Runtime.AdvanceWorker,
            Scope.to_job_args(scope, %{
              "instance_id" => attrs.instance_id,
              "token_id" => token.id,
              "node_id" => attrs.node_id
            })
          )
        end)

      {:multi_instance_join, spec} ->
        # The current token is consumed by an earlier effect in this same list, so "are any
        # siblings left?" is the whole question -- the same shape as deciding whether an end
        # event finishes the instance or just its branch.
        siblings =
          resources.token
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(
            instance_id == ^ctx[:instance].id and fork_id == ^spec.fork_id and
              status in [:active, :executing, :waiting]
          )
          |> Ash.read!(Scope.engine(scope))

        if siblings == [] do
          record_event(resources, ctx, :node_completed, %{"multi_instance" => "joined"})
          Enum.each(spec.targets, &continue_from_join(resources, ctx, &1, spec.as, scope))
        else
          record_event(resources, ctx, :branch_completed, %{
            "multi_instance" => "instance",
            "instances_remaining" => length(siblings)
          })
        end

      {:terminate_instance, outcome} ->
        killed = kill_live_tokens(resources, ctx, scope)

        # One event, not one per token. The question this row answers is "why did that branch
        # stop?", and it is answered by naming the node that terminated and how many branches
        # it took down -- the tokens themselves already carry `:dead`.
        record_event(resources, ctx, :instance_terminated, %{
          "outcome" => outcome,
          "terminated_by_node_id" => ctx[:token] && ctx[:token].node_id,
          "tokens_killed" => length(killed),
          "killed_token_ids" => Enum.map(killed, & &1.id),
          "killed_node_ids" => Enum.map(killed, & &1.node_id)
        })

        resources.instance.mark_completed!(
          ctx[:instance],
          to_outcome(outcome),
          Scope.engine(scope)
        )

        record_event(resources, ctx, :instance_completed, %{"outcome" => outcome})
        # A terminated child has completed as surely as one whose last branch ended, and its
        # call activity is waiting on it the same way.
        wake_parent(resources, ctx[:instance], outcome, scope)

      {:complete_instance, outcome} ->
        # A join this branch's end has stranded fires first, so its token is live when the
        # end event asks whether it is the last branch.
        release_stranded_joins(resources, graph, ctx[:instance], scope)
        complete_when_last(resources, ctx, outcome, scope)

      {:tasks, _task_specs} ->
        # Already handled in phase 1
        :ok

      {:candidates, {task_ref, candidate_attrs_list}} ->
        task_id = Map.fetch!(task_id_map, task_ref)

        Enum.each(candidate_attrs_list, fn attrs ->
          resources.task_candidate.create!(
            Map.put(attrs, :task_id, task_id),
            Scope.engine(scope)
          )
        end)

      {:timers, {task_ref, timer_specs}} ->
        attach_timers(resources, Map.fetch!(task_id_map, task_ref), timer_specs, ctx, scope)
    end)

    # A step that ended the instance has nothing left to release, and its `ctx[:instance]` is
    # the row from before it did; a plain end event already asked, before it completed.
    unless Enum.any?(effects, &ends_instance?/1) do
      release_stranded_joins(resources, graph, ctx[:instance], scope)
    end
  end

  # An event the interpreter labelled with a task's placeholder key names the task this step
  # just created. Only `:no_eligible_candidate` carries one; every other event passes as it was.
  defp with_task_id(attrs, task_id_map) do
    case Map.pop(attrs, :task_ref) do
      {nil, attrs} -> attrs
      {task_ref, attrs} -> Map.put(attrs, :task_id, Map.fetch!(task_id_map, task_ref))
    end
  end

  defp ends_instance?({kind, _}),
    do: kind in [:complete_instance, :terminate_instance, :error_instance]

  defp ends_instance?(_effect), do: false

  # Enqueues a task's timers and records the resulting job ids on the task, so
  # completing the task early can cancel them. Without the ids on the row there
  # is nothing to cancel and a decided task still fires its escalation.
  defp attach_timers(_resources, _task_id, [], _ctx, _scope), do: :ok

  defp attach_timers(resources, task_id, timer_specs, ctx, scope) do
    node_id = ctx[:token] && ctx[:token].node_id

    job_ids =
      Enum.flat_map(timer_specs, fn spec ->
        {args, due_at} = spec_args(spec)
        index = args["index"]
        key = AshBpmn.Runtime.TimerMoment.key(task_id, node_id, index, args["repetition"] || 1)

        args =
          args
          |> Map.put("task_id", task_id)
          |> then(&if(index != nil, do: Map.put(&1, "key", key), else: &1))

        # The ledger row is written BEFORE the Oban insert, and the job id attached after.
        # A crash between the two then leaves a row saying a timer was meant to exist, which
        # is evidence; the other order leaves a scheduled job nothing knows about, which is a
        # ghost.
        row =
          ledger_row(resources, scope, %{
            instance_id: ctx[:instance] && ctx[:instance].id,
            token_id: ctx[:token] && ctx[:token].id,
            task_id: task_id,
            node_id: node_id,
            kind: TimerLedger.timer_kind(args["kind"]),
            due_at: due_at,
            data: TimerLedger.data(args)
          })

        arm_task_timer(resources, spec, args, row, ctx, scope)
      end)

    task =
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^task_id)
      |> Ash.read_one!(Scope.engine(scope))

    resources.human_task.attach_timers!(task, job_ids, Scope.engine(scope))

    :ok
  end

  defp spec_args({:skip, args, due_at}), do: {args, due_at}
  defp spec_args({_worker, args, opts}), do: {args, Keyword.get(opts, :scheduled_at)}

  # `ifPast="skip"` on a moment already past (DESIGN.md §11.3): nothing is armed, and the skip
  # is written down twice -- a ledger row cancelled with reason `:past`, and a `:timer_skipped`
  # event -- so "why was nobody reminded?" has an answer either way the question is asked.
  #
  # A cycle whose every repetition was past is a skip too, of all of them at once.
  defp arm_task_timer(resources, {:skip, _args, due_at}, args, row, ctx, scope) do
    row && resources.timer_job.record_cancelled(row, :past, Scope.engine(scope))

    TimerLedger.skipped!(
      resources,
      scope,
      task_event(args, ctx),
      args,
      args["missed"] || 1,
      due_at
    )

    []
  end

  defp arm_task_timer(resources, {worker, _args, opts}, args, row, ctx, scope) do
    # A cycle armed late skips the repetitions already gone and arms the next one ahead.
    if args["missed"] do
      TimerLedger.skipped!(resources, scope, task_event(args, ctx), args, args["missed"], nil)
    end

    args = if row, do: Map.put(args, "timer_job_id", row.id), else: args

    # Every task timer carries its owner in `meta`, so a claim can cancel exactly the ones that
    # end at a claim (`until="claimed"`) and nothing else. A repeating one also carries its key,
    # so the firing that arms its next repetition can replace a copy rather than double it.
    meta =
      AshBpmn.Runtime.Oban.timer_meta(
        %{task_id: args["task_id"], kind: "task"}
        |> then(&if(args["until"], do: Map.put(&1, :until, args["until"]), else: &1))
        |> then(&if(args["cycle"], do: Map.put(&1, :key, args["key"]), else: &1))
      )

    {:ok, job} =
      AshBpmn.Runtime.Oban.insert(
        worker,
        Scope.to_job_args(scope, args),
        Keyword.put(opts, :meta, meta)
      )

    row && resources.timer_job.attach_job!(row, job.id, Scope.engine(scope))

    [job.id]
  end

  defp task_event(args, ctx) do
    %{
      instance_id: ctx[:instance] && ctx[:instance].id,
      token_id: ctx[:token] && ctx[:token].id,
      node_id: ctx[:token] && ctx[:token].node_id,
      task_id: args["task_id"]
    }
  end

  # A catch timer earns a ledger row; an ordinary advance job does not. This clause is
  # generic over every job the interpreter emits, so the gate is the worker module rather
  # than a flag threaded through the effect.
  defp insert_job(resources, AshBpmn.Runtime.CatchTimerWorker = worker, args, opts, scope) do
    row =
      ledger_row(resources, scope, %{
        instance_id: args["instance_id"],
        token_id: args["token_id"],
        node_id: args["node_id"],
        kind: :catch,
        due_at: Keyword.get(opts, :scheduled_at),
        data: TimerLedger.data(args)
      })

    args = if row, do: Map.put(args, "timer_job_id", row.id), else: args

    {:ok, job} = AshBpmn.Runtime.Oban.insert(worker, Scope.to_job_args(scope, args), opts)
    row && resources.timer_job.attach_job!(row, job.id, Scope.engine(scope))
    :ok
  end

  # A boundary timer earns a ledger row too, one per repetition of a cycle. A cycle armed with
  # every repetition already past arms nothing and records the skip; one armed late skips the
  # repetitions gone and arms the next.
  defp insert_job(resources, AshBpmn.Runtime.BoundaryTimerWorker = worker, args, opts, scope) do
    due_at = Keyword.get(opts, :scheduled_at)

    row =
      TimerLedger.row(resources, scope, %{
        instance_id: args["instance_id"],
        token_id: args["token_id"],
        node_id: args["boundary_id"],
        kind: :boundary,
        due_at: due_at,
        data: TimerLedger.data(args)
      })

    event = %{
      instance_id: args["instance_id"],
      token_id: args["token_id"],
      node_id: args["boundary_id"]
    }

    if args["skip"] do
      row && resources.timer_job.record_cancelled(row, :past, Scope.engine(scope))
      TimerLedger.skipped!(resources, scope, event, args, args["missed"], due_at)
    else
      if args["missed"],
        do: TimerLedger.skipped!(resources, scope, event, args, args["missed"], nil)

      args = if row, do: Map.put(args, "timer_job_id", row.id), else: args
      {:ok, job} = AshBpmn.Runtime.Oban.insert(worker, Scope.to_job_args(scope, args), opts)
      row && resources.timer_job.attach_job!(row, job.id, Scope.engine(scope))
    end

    :ok
  end

  defp insert_job(_resources, worker, args, opts, scope) do
    AshBpmn.Runtime.Oban.insert(worker, Scope.to_job_args(scope, args), opts)
    :ok
  end

  # `nil` when the host has not installed the ledger, which is a supported configuration --
  # the kind is optional exactly like the trigger kinds. Every caller must therefore treat
  # `nil` as "not installed" rather than as a failure.
  defp ledger_row(resources, scope, attrs), do: TimerLedger.row(resources, scope, attrs)

  # ── Instance failure ─────────────────────────────────────────────────────

  # The engine giving up, which the token lifecycle spells `:dead` and the instance `:failed`.
  # The token is killed rather than left `:executing` because `:executing` means "a job is
  # running this", and nothing is; `AshBpmn.retry_instance/2` finds it by the `token_id` on
  # the event and brings it back.
  #
  # One step like any other: the dead token, the `:failed` instance and the event that says why
  # commit together, under the instance's lock, and only while this job's claim still holds.
  # The instance is the locked re-read because the node may have run for a long time: a cancel
  # that landed meanwhile has already ended it, and `mark_failed` would refuse a non-running one.
  defp mark_instance_failed(
         resources,
         _instance,
         token,
         node_id,
         error,
         scope,
         why \\ %{}
       ) do
    resources
    |> step(token, scope, fn locked ->
      give_up(resources, locked, token, node_id, error, scope, why)
      :failed_permanently
    end)
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, :claim_lost} -> {:ok, :claim_lost}
      {:error, :instance_gone} -> {:ok, :skipped}
      {:error, reason} -> {:error, reason}
      {:raised, e, stacktrace} -> reraise(e, stacktrace)
    end
  end

  # `why` overrides the default reason, `"max_attempts_exceeded"`, for a give-up that is not
  # about attempts: an unhandled business error says so, and names its code.
  defp give_up(resources, instance, token, node_id, error, scope, why) do
    {also, why} = Map.pop(why, :also)
    killed = resources.token.kill!(token, Scope.engine(scope))
    FlightView.token_moved(instance, killed)

    if instance.status == :running do
      resources.instance.mark_failed!(instance, Scope.engine(scope))
    end

    resources.process_event.create!(
      %{
        instance_id: instance.id,
        token_id: token.id,
        kind: :action_failed,
        node_id: node_id,
        data:
          Map.merge(
            %{
              "reason" => "max_attempts_exceeded",
              "attempts" => token.attempts,
              # Bounded: the event is the engine's diagnostic, not a copy of the host's error
              # log.
              "error" => String.slice(error, 0, 500)
            },
            why
          )
      },
      Scope.engine(scope)
    )

    with {kind, data} <- also do
      resources.process_event.create!(
        %{
          instance_id: instance.id,
          token_id: token.id,
          kind: kind,
          node_id: node_id,
          data: data
        },
        Scope.engine(scope)
      )
    end
  end

  # A child that has finished wakes the token its parent left waiting.
  #
  # Direct, by the id the child was started with, rather than through the correlator. There is
  # nothing to correlate: the parent knows which child it started and the child records which
  # token is waiting. Routing the return through the sweep would add a delay and a delivery
  # guarantee to a reference that cannot be wrong.
  #
  # Nothing happens for an instance with no parent, which is nearly all of them.
  defp wake_parent(_resources, %{parent_token_id: nil}, _outcome, _scope), do: :ok

  defp wake_parent(resources, instance, outcome, scope) do
    with {:ok, parent, token, parent_scope} <- claim_parent(resources, instance, scope) do
      record_child_completed(resources, parent, token, instance, outcome, %{}, parent_scope)

      case AshBpmn.Runtime.Routing.outgoing(
             parent_graph(resources, parent, parent_scope),
             token.node_id
           ) do
        [flow | _] -> move_parent_token(resources, parent, token, flow["to"], parent_scope)
        [] -> resources.token.consume!(token, Scope.engine(parent_scope))
      end
    end
  end

  # A child that reached an error end event throws its error at the call activity waiting for
  # it, as Camunda propagates a child's error to its parent. An error boundary on the call
  # activity catching the code interrupts it and the parent leaves by the boundary's flow.
  #
  # Nothing catching it is an unhandled error, and the parent fails at the call activity -- an
  # incident there, which `AshBpmn.retry_instance/2` answers by starting the child again. It
  # used to be nothing at all: an errored child never woke its parent, which waited forever.
  defp throw_to_parent(_resources, %{parent_token_id: nil}, _outcome, _error, _scope), do: :ok

  defp throw_to_parent(resources, instance, outcome, error, scope) do
    with {:ok, parent, token, parent_scope} <- claim_parent(resources, instance, scope) do
      code = error["code"]

      record_child_completed(
        resources,
        parent,
        token,
        instance,
        outcome,
        %{"error_ref" => error["ref"], "error_code" => code},
        parent_scope
      )

      graph = parent_graph(resources, parent, parent_scope)

      case AshBpmn.Runtime.Routing.error_boundary(graph, token.node_id, code) do
        nil ->
          give_up(
            resources,
            parent,
            token,
            token.node_id,
            "child #{instance.id} ended with BPMN error '#{code}' and no error boundary on " <>
              "this call activity catches it",
            parent_scope,
            %{
              "reason" => "unhandled_error",
              "error_code" => code,
              "child_instance_id" => instance.id
            }
          )

        boundary_id ->
          resources.process_event.create!(
            %{
              instance_id: parent.id,
              token_id: token.id,
              node_id: boundary_id,
              kind: :activity_interrupted,
              data: %{
                "interrupted" => token.node_id,
                "error_ref" => get_in(graph, ["nodes", boundary_id, "error", "ref"]),
                "error_code" => code,
                "child_instance_id" => instance.id
              }
            },
            Scope.engine(parent_scope)
          )

          move_parent_token(resources, parent, token, boundary_id, parent_scope)
      end
    end
  end

  # The waiting parent token, claimed, with its instance and scope; or `:ok` when there is no
  # parent left to tell.
  #
  # `rollback_on_error?: false` because losing this claim is an ordinary answer -- the parent
  # branch was pruned -- and this runs inside the child's ending step. A failed action in a
  # transaction otherwise rolls the whole transaction back, which would undo the child's ending
  # over a parent that has simply gone.
  defp claim_parent(resources, instance, scope) do
    parent_scope = Scope.from_record(instance, actor: Map.get(scope, :actor))

    token =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id == ^instance.parent_token_id)
      |> Ash.read_one!(Scope.engine(parent_scope))

    with false <- is_nil(token),
         {:ok, token} <-
           resources.token.claim_waiting(
             token,
             Keyword.put(Scope.engine(parent_scope), :rollback_on_error?, false)
           ) do
      # The call activity's deadlines are moot once its child has finished.
      TimerLedger.cancel_boundaries(resources, token.id, :token_consumed, parent_scope)

      parent =
        resources.instance
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(id == ^token.instance_id)
        |> Ash.read_one!(Scope.engine(parent_scope))

      FlightView.token_moved(parent, token)
      {:ok, parent, token, parent_scope}
    else
      # The parent branch was pruned while the child ran -- a terminate, a cancel, or an
      # interrupting boundary above it. The child still finished, and its work still happened;
      # there is simply nobody left to tell.
      _ -> :ok
    end
  end

  defp record_child_completed(resources, parent, token, child, outcome, extra, scope) do
    resources.process_event.create!(
      %{
        instance_id: parent.id,
        token_id: token.id,
        node_id: token.node_id,
        kind: :child_completed,
        data:
          Map.merge(%{"child_instance_id" => child.id, "outcome" => to_outcome(outcome)}, extra)
      },
      Scope.engine(scope)
    )
  end

  defp parent_graph(resources, parent, scope) do
    AshBpmn.DefinitionLoader.load!(resources.definition, parent.definition_id, parent, scope).graph
  end

  defp move_parent_token(resources, parent, token, node_id, scope) do
    consumed = resources.token.consume!(token, Scope.engine(scope))
    FlightView.token_moved(parent, consumed)

    new_token =
      resources.token.create!(
        %{
          instance_id: parent.id,
          node_id: node_id,
          status: :active,
          parent_token_id: token.id,
          routing: token.routing || %{}
        },
        Scope.engine(scope)
      )

    FlightView.token_moved(parent, new_token)

    AshBpmn.Runtime.Oban.insert(
      AshBpmn.Runtime.AdvanceWorker,
      Scope.to_job_args(scope, %{
        "instance_id" => parent.id,
        "token_id" => new_token.id,
        "node_id" => node_id
      })
    )
  end

  # Starts the child a call activity is waiting for, naming the waiting token so the child's
  # completion knows where to go back to.
  #
  # The child is given the same subject as its parent. A call activity is the same work broken
  # out, not work about something else -- and a child whose subject had to be computed would
  # need a mapping vocabulary that nothing has asked for. The depth is inherited so a process
  # that calls itself is bounded by the same counter as everything else.
  #
  # So is `started_by_id`. The person accountable for the parent is accountable for the work
  # it broke out; the engine starts the child, but the engine's actor is not who caused it,
  # and a child naming nobody (or the engine) cannot act for the person who did. A parent
  # that names nobody passes nobody on: the engine's system actor has no id to fall back to.
  defp start_child_instance(resources, ctx, spec, scope) do
    instance = ctx[:instance]

    # The domain arrives in job args as a string -- they are JSON -- so it is normalized the
    # same way the worker normalized it to resolve `resources` in the first place. Passing the
    # raw value reaches `Module.get_attribute` with a binary, which fails somewhere that reads
    # like a bug in Ash rather than a bug here.
    case AshBpmn.start_instance(DomainResolver.module!(scope.domain),
           process: spec.key,
           version: Map.get(spec, :version),
           subject_type: instance.subject_type,
           subject_id: instance.subject_id,
           parent_instance_id: instance.id,
           parent_token_id: ctx[:token] && ctx[:token].id,
           trigger_depth: (instance.trigger_depth || 0) + 1,
           # The same work broken out runs in the same context: a child is never more live
           # than its parent (`AshBpmn.ExecutionContext`).
           execution_context: instance.execution_context,
           started_by_id: instance.started_by_id,
           actor: Map.get(scope, :actor),
           tenant: Map.get(scope, :tenant)
         ) do
      {:ok, child} ->
        record_event(resources, ctx, :child_started, %{
          "process_key" => spec.key,
          "child_instance_id" => child.id,
          "child_definition_id" => child.definition_id
        })

      {:error, reason} ->
        # Raising rolls the whole step back -- the park and the `:node_entered` event with it --
        # so the token is `:executing` under this job's claim again, and the failure takes the
        # service task's path: handed back for Oban's retry, and on the last attempt the
        # instance `:failed` with `:action_failed` naming the call activity and this message.
        #
        # This used to raise after the park had committed. The retry then found the token
        # `:waiting`, not `:active`, and skipped, so the parent waited for a child that was
        # never started, forever. Not starting the child is a fault, not a business error the
        # child threw, so an error boundary on the call activity does not catch it and the
        # give-up is the whole answer.
        raise "call activity #{spec.node_id} could not start #{spec.key}: #{describe_start_error(reason)}"
    end
  end

  defp describe_start_error(reason) when is_binary(reason), do: reason
  defp describe_start_error(%{__exception__: true} = e), do: Exception.message(e)
  defp describe_start_error(reason), do: inspect(reason)

  # Mints the token the fan-out was holding back, once the last instance has finished.
  #
  # Routing comes from the *joining* token, minus the element key -- which is deliberate. Each
  # instance ran for one element and carrying any single one of them past the join would make
  # the continuation look like it belonged to whichever branch happened to finish last.
  defp continue_from_join(resources, ctx, target_node_id, element_key, scope) do
    routing = Map.drop((ctx[:token] && ctx[:token].routing) || %{}, [element_key])

    new_token =
      resources.token.create!(
        %{
          instance_id: ctx[:instance].id,
          node_id: target_node_id,
          status: :active,
          routing: routing
        },
        Scope.engine(scope)
      )

    AshBpmn.Runtime.Oban.insert(
      AshBpmn.Runtime.AdvanceWorker,
      Scope.to_job_args(scope, %{
        "instance_id" => ctx[:instance].id,
        "token_id" => new_token.id,
        "node_id" => target_node_id
      })
    )
  end

  # An end event ends *its branch*. The instance is finished when the last branch reaches one.
  #
  # This used to complete unconditionally, and the interpreter's own comment claimed
  # `complete_instance` was "idempotent about that". It was not: the first branch to reach an
  # end completed the instance and the second failed `StatusIsRunning`, so an ordinary
  # parallel fork whose branches have their own end events -- legal BPMN, and what every
  # non-interrupting boundary produces -- could not run at all. The job then retried and
  # failed the same way until `max_attempts`.
  #
  # The current token has already been consumed by the `consume_token` effect, which is
  # applied earlier in the same list, so "are any live tokens left?" is the whole question.
  # `:waiting` counts as live: a branch parked on an approval has not finished, and completing
  # the instance around it would strand it exactly as a cancel used to.
  defp complete_when_last(resources, ctx, outcome, scope) do
    remaining =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        instance_id == ^ctx[:instance].id and status in [:active, :executing, :waiting]
      )
      |> Ash.read!(Scope.engine(scope))

    if remaining == [] do
      resources.instance.mark_completed!(ctx[:instance], to_outcome(outcome), Scope.engine(scope))
      record_event(resources, ctx, :instance_completed, %{"outcome" => outcome})
      wake_parent(resources, ctx[:instance], outcome, scope)
    else
      # Recorded, because "this branch finished and the process did not" is a fact somebody
      # reading the log will want, and its absence is what makes a stuck parallel process hard
      # to reason about.
      record_event(resources, ctx, :branch_completed, %{
        "outcome" => outcome,
        "branches_remaining" => length(remaining)
      })
    end
  end

  # Every live branch of the instance except the one that just terminated it.
  #
  # `:waiting` is in the list and is the case that makes this work at all: a branch parked on
  # an approval has no job to cancel and no worker to interrupt, so terminating without killing
  # it would leave a token that waits forever on an instance that has already completed --
  # which is precisely the shape a terminate end event exists to prevent.
  #
  # The current token is excluded because the interpreter already consumed it, and consumed is
  # not dead: it finished, it did not get cut off.
  defp kill_live_tokens(resources, ctx, scope) do
    current_id = ctx[:token] && ctx[:token].id
    instance_id = ctx[:instance].id

    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance_id and status in [:active, :executing, :waiting])
    |> Ash.read!(Scope.engine(scope))
    |> Enum.reject(&(&1.id == current_id))
    |> Enum.map(fn token ->
      killed = resources.token.kill!(token, Scope.engine(scope))
      FlightView.token_moved(ctx[:instance], killed)
      killed
    end)
  end

  # Outcomes reach here as a string from the diagram or as an atom from a host completing a
  # task. Both are legal inputs and both are stored as text.
  defp to_outcome(nil), do: nil
  defp to_outcome(outcome) when is_binary(outcome), do: outcome
  defp to_outcome(outcome) when is_atom(outcome), do: Atom.to_string(outcome)

  defp record_event(resources, ctx, kind, extra) do
    scope = ctx[:scope]

    attrs = %{
      instance_id: ctx[:instance].id,
      kind: kind,
      data: Map.merge(extra, ctx[:assigns] || %{})
    }

    attrs =
      if ctx[:token] do
        Map.put(attrs, :token_id, ctx[:token].id)
      else
        attrs
      end

    resources.process_event.create!(attrs, Scope.engine(scope))
  end
end
