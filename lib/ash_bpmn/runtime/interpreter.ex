# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.Interpreter do
  @moduledoc """
  Node execution dispatcher — interprets each BPMN node type.

  Called by AdvanceWorker with the graph, node config, and context.
  Returns `{:ok, actions}` where actions is a list of effects to apply
  (create tokens, events, enqueue jobs, complete instance, etc.).

  ## `ash:call` service tasks, and idempotency

  A service task may be bound either to the host's `AshBpmn.ActionInvoker` (the
  legacy `ash:taskConfig action=`) or, with `ash:call`, directly to a host Ash
  action declared in a domain's `callables` block. Both bindings evaluate the same
  declared FEEL inputs from the same context and promote onto the token under the
  same gating; the compiler guarantees a node carries exactly one of them.

  The `ash:call` invocation goes through `AshBpmn.Scope.engine/1` — the actor and
  the instance's tenant travel on every call, and the private context flag marks it
  for the `AshBpmn.Checks.AshBpmnInteraction` bypass the host's policies recognise.
  Nothing is authorized away: if the host's policies do not admit the engine, the
  call fails like any other.

  **Idempotency contract (usage rules 12 and 14):** node execution may run twice
  under Oban redelivery. The token claim gate makes double-advance safe, but the
  invoked action itself must tolerate a second invocation — exactly the contract an
  `ActionInvoker` callback owes. A callable that charges a card or sends an email
  on every run will do both twice on redelivery; make it idempotent in the action.

  What makes that possible is the **invocation key**, `{instance_id, token_id, node_id}`:
  the same on every redelivery of one execution of the node, and different for the
  next execution of it. The invoker finds it at `ctx[:invocation_key]`; an `ash:call`
  callable finds it in the action's context, at `context.ash_bpmn.invocation_key`.

  Beside it travels the instance's **trigger depth** -- `ctx[:trigger_depth]` for the
  invoker, `context.ash_bpmn.trigger_depth` for a callable -- which a host stamps on the
  rows the step writes so that a process writing what its own trigger watches is bounded
  (see `AshBpmn.Triggers.Correlator`).
  Record the result under the key and return the recorded result when the key
  comes back.

  ## Effects only in `:live`

  Both bindings have effects, so both run only for a `:live` instance
  (`AshBpmn.ExecutionContext`), and the callee is told: `ctx[:execution_context]` for the
  invoker, `context.ash_bpmn.execution_context` for a callable, `:live` either way. In
  `:scenario`, `:eval` or `:shadow` the task answers from the `ash:stub` its process declares
  for it and records `:action_simulated`; with no stub, or with a context that is missing,
  unknown or unreadable, it is refused (`AshBpmn.EffectRefused`) and the instance fails at the
  task without a retry.
  """

  alias AshBpmn.Runtime.Promotion
  alias AshBpmn.Runtime.Routing
  alias AshBpmn.Runtime.TimerMoment

  @doc """
  Dispatches execution for a single node.

  Returns `{:ok, effects}` where effects is a keyword list of:
    * `{:tokens, [token_attrs]}` — new tokens to create
    * `{:events, [event_attrs]}` — process events to record
    * `{:jobs, [{worker, args, opts}]}` — jobs to enqueue
    * `{:complete_instance, outcome}` — mark instance completed
    * `{:tasks, [{task_ref, task_attrs}]}` — human tasks to create
    * `{:candidates, {task_ref, [cand_attrs]}}` — candidates for that task
    * `{:timers, {task_ref, [{worker, args, opts}]}}` — timer jobs to enqueue and
      record on the task, so completing it early can cancel them

  `task_ref` is an opaque placeholder that ties the three task effects together;
  the worker resolves it to the created row's real id.
    * `{:consume_token, true}` — consume the current token
    * `{:start_child, spec}` — start a child instance that names this token as its parent
    * `{:multi_instance_join, spec}` — consume; the last instance of the fan-out follows on
    * `{:terminate_instance, outcome}` — kill every other live token, then complete
    * `{:error_instance, {outcome, error}}` — the same, but ending `:errored` not completed

  Returns `{:error, {:bpmn_error, code, details}}` when a service or send task's callee threw a
  business error that no error boundary on the task catches: an unhandled error, which the
  worker fails the instance on at once, because retrying an answer gets the same answer.
    * `{:park_token, attrs}` — park the token as `:waiting`, recording what it listens
      for. `%{}` for a user task: nothing correlates to it, because the completion
      addresses the token by id. A catch event fills in the correlation key and signature.
  """
  @spec dispatch(map(), String.t(), map(), map()) ::
          {:ok, keyword()} | {:error, String.t() | {:bpmn_error, String.t(), map()}}
  def dispatch(graph, node_id, node, ctx) do
    type = node["type"]

    # A multi-instance activity is dispatched twice in two different senses. The first token
    # to arrive carries no element, and fans out one token per element of the collection. Each
    # of those *does* carry one, and runs the activity body exactly as an ordinary token
    # would. The marker in `routing` is what tells them apart, which is why fanning out has to
    # be checked before the node type is.
    cond do
      node["multi_instance"] && not multi_instance_element?(node, ctx) ->
        fan_out(graph, node_id, node, ctx)

      node["multi_instance"] ->
        with {:ok, effects} <- dispatch_node(graph, node_id, node, type, ctx) do
          {:ok, join_instead_of_following(effects, node, ctx)}
        end

      true ->
        dispatch_node(graph, node_id, node, type, ctx)
    end
  end

  # An instance of a multi-instance activity does everything an ordinary token does *except*
  # carry the branch onward: only the last of the fan-out may do that.
  #
  # So the tokens and jobs `follow_flows/3` produced are replaced by one join effect naming
  # where they were going. The alternative -- letting each instance follow the flow and
  # deduplicating afterwards -- would run whatever comes next N times before anything noticed.
  defp join_instead_of_following(effects, node, ctx) do
    targets =
      effects
      |> Keyword.get_values(:tokens)
      |> List.flatten()
      |> Enum.map(& &1.node_id)

    # Appended, not `Keyword.put`, which prepends -- and order is the whole of it. The join
    # asks whether any siblings are still live, and the answer is only meaningful once this
    # token has been consumed by the `consume_token` effect earlier in the list. Put first, it
    # counts itself and no fan-out ever joins.
    (effects
     |> Keyword.delete(:tokens)
     |> Keyword.delete(:jobs)) ++
      [
        multi_instance_join: %{
          fork_id: ctx[:token] && ctx[:token].fork_id,
          node_id: ctx[:token] && ctx[:token].node_id,
          # Carried on the effect rather than read back off the context, because the worker
          # has no other way to know which routing key was the element's.
          as: get_in(node, ["multi_instance", "as"]),
          targets: targets
        }
      ]
  end

  defp dispatch_node(graph, node_id, node, type, ctx) do
    case type do
      "startEvent" ->
        start_event(graph, node_id, node, ctx)

      "endEvent" ->
        end_event(graph, node_id, node, ctx)

      "serviceTask" ->
        service_task(graph, node_id, node, ctx)

      # A send task is a service task with a different icon: it is configured the same
      # way and dispatched through the same path.
      "sendTask" ->
        service_task(graph, node_id, node, ctx)

      "businessRuleTask" ->
        business_rule_task(graph, node_id, node, ctx)

      "userTask" ->
        user_task(graph, node_id, node, ctx)

      "exclusiveGateway" ->
        exclusive_gateway(graph, node_id, node, ctx)

      "parallelGateway" ->
        parallel_gateway(graph, node_id, node, ctx)

      "intermediateCatchEvent" ->
        intermediate_catch_event(graph, node_id, node, ctx)

      "boundaryEvent" ->
        boundary_event(graph, node_id, node, ctx)

      "intermediateThrowEvent" ->
        signal_throw(graph, node_id, node, ctx)

      "callActivity" ->
        with_boundary_timers(call_activity(node_id, node, ctx), graph, node_id, ctx)

      # Sugar. A receive task *is* a message catch, so it dispatches as one rather than
      # through a parallel implementation that would have to be kept in step. What the activity
      # shape adds is somewhere to attach a deadline, which an event cannot carry.
      "receiveTask" ->
        with_boundary_timers(
          intermediate_catch_event(graph, node_id, node, ctx),
          graph,
          node_id,
          ctx
        )

      other ->
        {:error, "unsupported node type: #{other}"}
    end
  end

  # ── startEvent ───────────────────────────────────────────────────────────

  defp start_event(graph, node_id, _node, ctx) do
    outgoing = find_outgoing_flows(graph, node_id)

    # The start token is consumed like any other: the branch continues on the
    # token minted for the next node. Leaving it executing strands a token on
    # the start event for the life of the instance.
    effects =
      [
        consume_token: true,
        events: [event_attrs(ctx, node_id, :node_entered)]
      ] ++ follow_flows(graph, outgoing, ctx)

    {:ok, effects}
  end

  # ── endEvent ─────────────────────────────────────────────────────────────

  defp end_event(_graph, node_id, node, ctx) do
    outcome = node["outcome"]

    # An ordinary end event ends *this branch*. Under a parallel gateway the instance is only
    # finished when the last branch reaches one, and `complete_instance` is idempotent about
    # that. A terminate end event ends the *process*: every other live branch stops where it
    # stands, whatever it was doing.
    #
    # Which is why it is a separate effect rather than a flag on the same one. The killing is
    # not a detail of completing -- it is the whole difference, it touches rows this token
    # knows nothing about, and it has to be auditable on its own.
    # An error end event throws: it ends every branch like terminate does, and ends the
    # instance in a state that says the process worked exactly as designed and the design says
    # this ends badly. The compiler refuses both markers on one end event, so the first two
    # branches cannot both match.
    effects =
      cond do
        node["error"] ->
          [
            consume_token: true,
            events: [
              event_attrs(ctx, node_id, :node_completed, %{
                "outcome" => outcome,
                "error_ref" => node["error"]["ref"],
                "error_code" => node["error"]["code"]
              })
            ],
            error_instance: {outcome, node["error"]}
          ]

        node["terminate"] ->
          [
            consume_token: true,
            events: [event_attrs(ctx, node_id, :node_completed, %{"outcome" => outcome})],
            terminate_instance: outcome
          ]

        true ->
          [
            consume_token: true,
            events: [event_attrs(ctx, node_id, :node_completed, %{"outcome" => outcome})],
            complete_instance: outcome
          ]
      end

    {:ok, effects}
  end

  # ── serviceTask ─────────────────────────────────────────────────────────

  # ── businessRuleTask ─────────────────────────────────────────────────────

  # The graph asks a question and routes on the answer; it does not know how the answer was
  # reached. Everything about *what* a decision is belongs to the host's
  # `AshBpmn.DecisionResolver`, which is the same arrangement service tasks and human tasks
  # already have, and for the same reason: a rule inside the graph is a rule every other caller
  # bypasses.
  defp business_rule_task(graph, node_id, node, ctx) do
    resolver = AshBpmn.Config.decision_resolver!()
    decision = node["decision"] || %{}
    ref = decision["ref"]

    with {:ok, inputs} <- resolve_inputs(node["inputs"] || [], ctx, node_id),
         {:ok, raw} <-
           invoke_decision(resolver, ref, inputs, ctx, node_id, decision["name"]),
         {:ok, result} <- AshBpmn.DecisionResolver.normalize_result(raw),
         {:ok, routing} <-
           Promotion.promote(node["promote"] || [], result.outputs, node_id) do
      outgoing = find_outgoing_flows(graph, node_id)

      # Merged over what this token already carried, so a chain of decision nodes accumulates
      # rather than overwrites. `follow_flows/3` reads it back out of the context and puts it
      # on every child token it creates.
      ctx = Map.put(ctx, :routing_override, Map.merge(current_routing(ctx), routing))

      effects =
        [
          consume_token: true,
          events: [
            event_attrs(ctx, node_id, :node_completed),
            event_attrs(ctx, node_id, :decision_evaluated, %{
              "decision_ref" => ref,
              "decision_version" => normalize_version(result[:version]),
              "rule_ids" => result[:rule_ids] || [],
              # The inputs, and only the *promoted* outputs. A decision's full result is the
              # decision layer's record to keep, and duplicating it here would produce two logs
              # that can disagree.
              "inputs" => Map.new(inputs, fn {k, v} -> {k, inspect_value(v)} end),
              "promoted" => routing
            })
          ]
        ] ++ follow_flows(graph, outgoing, ctx)

      {:ok, effects}
    else
      {:error, reason} ->
        # Same convention as a service task: raise, so Oban retries and the instance fails
        # after max_attempts rather than routing itself down a branch nobody chose.
        raise "business rule task '#{node_id}' failed: #{inspect(reason)}"
    end
  end

  # One resolver for every node kind that declares FEEL inputs -- a decision call and an
  # action call take their arguments from the same context, evaluated the same way, so
  # their snapshot entries are interchangeable by construction.
  defp resolve_inputs(inputs, ctx, node_id) do
    expr_ctx = build_expr_ctx(ctx)

    Enum.reduce_while(inputs, {:ok, %{}}, fn input, {:ok, acc} ->
      case AshBpmn.Feel.evaluate(AshBpmn.Feel.print(input["from"]), expr_ctx) do
        {:ok, value} ->
          {:cont, {:ok, Map.put(acc, input["name"], value)}}

        {:error, reason} ->
          {:halt,
           {:error, "node #{node_id}: input '#{input["name"]}' could not be evaluated: #{reason}"}}
      end
    end)
  end

  defp invoke_decision(resolver, ref, inputs, ctx, node_id, decision_name) do
    context = decision_context(ctx, node_id, decision_name)

    case resolver.decide(ref, inputs, context) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
      other -> {:error, "decision resolver returned #{inspect(other)}"}
    end
  end

  defp decision_context(ctx, node_id, decision_name) do
    %{
      subject: ctx[:subject],
      actor: ctx[:actor],
      tenant: ctx[:tenant],
      instance: ctx[:instance],
      token: ctx[:token],
      node_id: node_id,
      decision_name: decision_name
    }
  end

  # A token carries routing, not business data, and this is where that stops being a
  # convention and becomes a check. Only declared signals are promoted; each must be a scalar;
  # names and values are length-bounded. A decision that hands back a nested map does not get
  # to put it on the token. The gate itself — struct normalisation, dotted-path lookup, the
  # scalar check and its error — is `AshBpmn.Runtime.Promotion`, shared by every node kind
  # that promotes.

  defp current_routing(ctx) do
    cond do
      is_map(ctx[:routing_override]) ->
        ctx[:routing_override]

      match?(%{routing: routing} when is_map(routing), ctx[:token]) ->
        ctx[:token].routing

      true ->
        %{}
    end
  end

  defp normalize_version(nil), do: nil
  defp normalize_version(version) when is_binary(version), do: version
  defp normalize_version(version), do: to_string(version)

  defp inspect_value(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  defp inspect_value(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: value

  defp inspect_value(value), do: inspect(value, limit: 5)

  # The compiler guarantees exactly one binding per service task (both or neither is
  # refused at publish), so dispatching on the presence of "call" is total: the legacy
  # `ash:taskConfig action=` goes to the host's ActionInvoker, `ash:call` to a host
  # Ash action invoked through the engine scope. Both take their arguments from the
  # same declared FEEL inputs and promote onto the token under the same gating.
  #
  # Both bindings have effects, so both sit behind one gate (see "Effects only in `:live`"
  # above). It is read first: a refusal needs nothing else from the instance.
  defp service_task(graph, node_id, node, ctx) do
    case effect_gate(node_id, node, ctx[:instance]) do
      {:refused, refused} ->
        # An incident: the same context gives the same answer, so it is not retried. The
        # instance fails at the task, beside an `:effect_refused` event saying why.
        {:error,
         {:incident, :effect_refused, Exception.message(refused),
          AshBpmn.EffectRefused.to_event_data(refused)}}

      {how, context} ->
        ctx =
          ctx
          |> Map.put(:invocation_key, invocation_key(ctx, node_id))
          |> Map.put(:trigger_depth, trigger_depth(ctx))
          |> Map.put(:execution_context, context)

        cond do
          how == :stub -> stubbed_service_task(graph, node_id, node, ctx)
          is_map_key(node, "call") -> ash_call_task(graph, node_id, node, ctx)
          true -> invoker_service_task(graph, node_id, node, ctx)
        end
    end
  end

  defp effect_gate(node_id, node, instance) do
    case AshBpmn.ExecutionContext.of(instance) do
      {:ok, :live} ->
        {:invoke, :live}

      {:ok, context} when is_map_key(node, "stub") ->
        {:stub, context}

      {:ok, context} ->
        {:refused, refused(node_id, node, context, :not_live)}

      {:error, problem} ->
        {:refused, refused(node_id, node, nil, problem)}
    end
  end

  defp refused(node_id, node, context, reason) do
    %AshBpmn.EffectRefused{
      action: binding_name(node),
      node_id: node_id,
      execution_context: context,
      reason: reason
    }
  end

  defp binding_name(%{"call" => %{"ref" => ref}}), do: ref
  defp binding_name(node), do: node["action"]

  # ── serviceTask outside :live, answered from its ash:stub ───────────────

  # The stub stands in for the callee and nothing else: the declared inputs are still
  # evaluated (an input that cannot be built fails here as it would live), the stub's outputs
  # are FEEL over the same context, and they go through the same promotion gate a real result
  # does. Nothing is invoked; the event says so, and names the context.
  defp stubbed_service_task(graph, node_id, node, ctx) do
    action = binding_name(node)

    with {:ok, inputs} <- resolve_inputs(node["inputs"] || [], ctx, node_id),
         {:ok, outputs} <- resolve_inputs(node["stub"]["outputs"] || [], ctx, node_id) do
      case Promotion.promote(node["promote"] || [], outputs, node_id) do
        {:ok, routing} ->
          ctx = Map.put(ctx, :routing_override, Map.merge(current_routing(ctx), routing))

          {:ok,
           service_task_effects(graph, node_id, action, inputs, routing, ctx, :action_simulated)}

        {:error, reason} ->
          raise "service task '#{action}' stub failed: #{inspect(reason)}"
      end
    end
  end

  # The token is what a redelivery shares with the attempt it repeats: a retry, a claim taken
  # back after a crash and `AshBpmn.retry_instance/2` all re-run the same token row, while a
  # second visit to the node (a loop, a fan-out instance) runs a token of its own. So the key
  # names the token, and the instance and node beside it make it readable on its own.
  defp invocation_key(ctx, node_id), do: {ctx[:instance].id, ctx[:token].id, node_id}

  # The hop the instance was started at (`AshBpmn.Triggers.Correlator`). Handed to whatever
  # the step writes through, so the host can stamp it on the rows it audits and the next lap
  # of a trigger cycle is counted rather than mistaken for a person's write.
  defp trigger_depth(ctx), do: (ctx[:instance] && ctx[:instance].trigger_depth) || 0

  # ── serviceTask, ash:call binding ────────────────────────────────────────

  # A call on a callable the host declared in a domain's `callables` block. The
  # resolution is the same walk publish verification did, so a diagram that verified
  # is the diagram that executes; a snapshot whose callable has since disappeared
  # fails here rather than being silently skipped.
  defp ash_call_task(graph, node_id, node, ctx) do
    ref = node["call"]["ref"]

    with {:ok, callable} <- resolve_callable(ref),
         {:ok, inputs} <- resolve_inputs(node["inputs"] || [], ctx, node_id),
         {:ok, result} <- invoke_callable(callable, inputs, ctx) do
      # A map result is the callee's outputs; only declared, scalar signals may be
      # promoted onto the token, under exactly the gating a decision result goes
      # through. A struct result is a map too, and the gate normalises it to a
      # plain map before looking anything up. Any other result promotes nothing.
      outputs = if is_map(result), do: result, else: %{}

      case Promotion.promote(node["promote"] || [], outputs, node_id) do
        {:ok, routing} ->
          ctx = Map.put(ctx, :routing_override, Map.merge(current_routing(ctx), routing))
          {:ok, service_task_effects(graph, node_id, ref, inputs, routing, ctx)}

        {:error, reason} ->
          raise "service task '#{ref}' failed: #{inspect(reason)}"
      end
    else
      {:error, reason} ->
        case AshBpmn.BpmnError.from_failure(reason) do
          {code, details} ->
            throw_error(graph, node_id, code, details, ctx)

          nil ->
            # Same convention as the invoker path: raise, so Oban retries and the
            # instance fails after max_attempts rather than routing itself down a
            # branch nobody chose.
            raise "service task '#{node_id}' (ash:call '#{ref}') failed: #{inspect(reason)}"
        end
    end
  end

  @doc """
  Resolves an `ash:call` ref — spelled `"Domain.name"`, or bare against the configured
  domains — to the callable it names.

  Walks the configured ash domains (`AshBpmn.Runtime.DomainResolver.domains/0`) and
  returns the first domain whose `callables` contain the ref, together with the
  resource and action it names and the action's type. Publish verification
  (`AshBpmn.Compiler.Verify`) and the runtime resolve through this one function, so
  the allowlist that accepted the diagram is the allowlist that executes it.

  Fully total: unknown domains, unknown names and domain mismatches are an
  `{:error, _}`, never a raise.
  """
  @spec resolve_callable(String.t()) ::
          {:ok,
           %{
             required(:ref) => String.t(),
             required(:domain) => module(),
             required(:resource) => module(),
             required(:action) => atom(),
             required(:action_type) => :action | :create | :update | :destroy | :read
           }}
          | {:error, String.t()}
  def resolve_callable(ref) when is_binary(ref) do
    resolved =
      AshBpmn.Runtime.DomainResolver.domains()
      |> Enum.find_value(fn domain ->
        if AshBpmn.Domain.callable?(domain, ref) do
          domain_callable(domain, ref)
        end
      end)

    case resolved do
      nil ->
        {:error, "no configured ash domain declares it"}

      callable ->
        {:ok, callable}
    end
  end

  defp domain_callable(domain, ref) do
    name = ref |> String.split(".") |> List.last() |> String.to_existing_atom()

    Enum.find_value(AshBpmn.Domain.callables(domain), fn
      %{name: ^name, resource: resource, action: action} ->
        action_info = Ash.Resource.Info.action(resource, action)

        if action_info do
          %{
            ref: ref,
            domain: domain,
            resource: resource,
            action: action,
            action_type: action_info.type
          }
        end

      _ ->
        nil
    end)
  end

  # The action is invoked by its type: generic through an action input, the mutating
  # kinds through a changeset and the matching entry point. Every call carries the
  # engine scope -- actor, tenant, and the private flag the host's policies recognise
  # (usage rule 15). The tenant is the ctx's, which is the instance's own -- what the
  # engine's other calls travel with.
  defp invoke_callable(
         %{resource: resource, action: action, action_type: action_type},
         inputs,
         ctx
       ) do
    scope = %AshBpmn.Scope{actor: ctx[:actor], tenant: ctx[:tenant]}

    opts =
      scope
      |> AshBpmn.Scope.engine()
      |> Keyword.update!(
        :context,
        &Map.put(&1, :ash_bpmn, %{
          invocation_key: ctx.invocation_key,
          trigger_depth: ctx[:trigger_depth] || 0,
          execution_context: ctx[:execution_context]
        })
      )

    case action_type do
      :action ->
        resource
        |> Ash.ActionInput.for_action(action, inputs)
        |> Ash.run_action(opts)

      :create ->
        resource
        |> Ash.Changeset.for_action(action, inputs)
        |> Ash.create(opts)

      :update ->
        resource
        |> Ash.Changeset.for_action(action, inputs)
        |> Ash.update(opts)

      :destroy ->
        resource
        |> Ash.Changeset.for_action(action, inputs)
        |> Ash.destroy(opts)

      other ->
        {:error, "callable action type #{inspect(other)} is not invocable by ash:call"}
    end
  end

  # ── serviceTask, legacy ash:taskConfig binding ──────────────────────────

  defp invoker_service_task(graph, node_id, node, ctx) do
    action = node["action"]
    invoker = AshBpmn.Config.action_invoker!()

    with {:ok, inputs} <- resolve_inputs(node["inputs"] || [], ctx, node_id) do
      # The evaluated inputs travel to the invoker, not the source text: the same
      # resolved map a decision call would hand the resolver.
      ctx = Map.put(ctx, :inputs, inputs)

      case invoker.invoke(action, ctx) do
        :ok ->
          {:ok, service_task_effects(graph, node_id, action, inputs, %{}, ctx)}

        # A map result is the action's outputs; only declared, scalar signals may be
        # promoted onto the token, under exactly the gating a decision result goes
        # through. A struct result is a map too, and the gate normalises it to a
        # plain map before looking anything up. `:ok`, or `{:ok, thing}` where thing
        # is not a map, promotes nothing.
        {:ok, result} when is_map(result) ->
          case Promotion.promote(node["promote"] || [], result, node_id) do
            {:ok, routing} ->
              ctx = Map.put(ctx, :routing_override, Map.merge(current_routing(ctx), routing))
              {:ok, service_task_effects(graph, node_id, action, inputs, routing, ctx)}

            {:error, reason} ->
              raise "service task '#{action}' failed: #{inspect(reason)}"
          end

        {:ok, _result} ->
          {:ok, service_task_effects(graph, node_id, action, inputs, %{}, ctx)}

        {:error, reason} ->
          case AshBpmn.BpmnError.from_failure(reason) do
            {code, details} ->
              throw_error(graph, node_id, code, details, ctx)

            nil ->
              # Raise so Oban retries; the worker will catch after max_attempts
              raise "service task '#{action}' failed: #{inspect(reason)}"
          end
      end
    end
  end

  # A callee's business error: an answer, not a fault, so it is never retried. An error
  # boundary on the task catching its code interrupts the task and leaves by the boundary's
  # flow, the token entering the boundary the way a timer's would. Nothing catching it is an
  # unhandled error, handed back for the worker to fail the instance on: there is no enclosing
  # scope for it to propagate to, because this subset has no sub-processes, and a child's
  # errors reach its parent only by an error end event, which says so in the child's diagram.
  defp throw_error(graph, node_id, code, details, ctx) do
    case Routing.error_boundary(graph, node_id, code) do
      nil ->
        {:error, {:bpmn_error, code, details}}

      boundary_id ->
        {:ok,
         [
           consume_token: true,
           events: [
             event_attrs(ctx, boundary_id, :activity_interrupted, %{
               "interrupted" => node_id,
               "error_ref" => get_in(graph, ["nodes", boundary_id, "error", "ref"]),
               "error_code" => code,
               # Bounded: the event is the engine's diagnostic, not the callee's record.
               "details" => details |> inspect(limit: 20) |> String.slice(0, 500)
             })
           ]
         ] ++ enter_node(graph, boundary_id, ctx)}
    end
  end

  defp service_task_effects(
         graph,
         node_id,
         action,
         inputs,
         promoted,
         ctx,
         kind \\ :action_invoked
       ) do
    outgoing = find_outgoing_flows(graph, node_id)

    effects =
      [
        consume_token: true,
        events: [
          event_attrs(ctx, node_id, :node_completed),
          event_attrs(ctx, node_id, kind, %{
            "action" => action,
            # Bounded the same way the decision event bounds its inputs: the values are
            # the engine's diagnostic, not the invoker's audit log.
            "inputs" => Map.new(inputs, fn {k, v} -> {k, inspect_value(v)} end),
            "promoted" => promoted,
            "execution_context" => to_string(ctx[:execution_context])
          })
        ]
      ] ++ follow_flows(graph, outgoing, ctx)

    effects
  end

  # ── userTask ─────────────────────────────────────────────────────────────

  # The task's deadlines are resolved before anything else is asked of the host: a timer whose
  # data is missing is an incident at this node, and an incident must not first have asked the
  # resolver for candidates (or its nobody-eligible fallback, which a host may act on).
  defp user_task(graph, node_id, node, ctx) do
    now = DateTime.utc_now()

    with {:ok, timer_specs, dates} <- task_deadlines(node_id, node, ctx, now),
         {:ok, boundary_jobs} <- boundary_timer_jobs(graph, node_id, ctx, now) do
      user_task(graph, node_id, node, ctx, {timer_specs, boundary_jobs, dates})
    end
  end

  # The task's dates and timers, in the one order in which each can read what the ones before
  # it resolved (DESIGN.md §11.3, §11.5):
  #
  #   1. the explicit due date;
  #   2. with none, the expire timers, because the due date falls back to the expiry instant;
  #   3. the follow-up date, which may read the due date;
  #   4. every other timer, which may read both (`= task.follow_up_at`,
  #      `= task.due_at - duration("PT1H")`).
  #
  # So a timer reads the dates the task is created with, never a null for a date it has. Only a
  # genuine cycle stays null, and so an incident: an expire timer that reads the due date its own
  # instant supplies.
  defp task_deadlines(node_id, node, ctx, now) do
    schedule = node["schedule"] || %{}
    timers = Enum.with_index(node["timers"] || [])

    with {:ok, explicit_due} <- explicit_due(node_id, schedule, ctx, now) do
      {first, rest} =
        if explicit_due,
          do: {[], timers},
          else: Enum.split_with(timers, fn {timer, _} -> timer["kind"] == "expire" end)

      with {:ok, first_specs} <-
             task_timer_specs(node_id, first, ctx, now, task_ctx(now, explicit_due, nil)),
           due_at = explicit_due || expire_instant(Enum.map(first_specs, &elem(&1, 1))),
           {:ok, follow_up_at} <- follow_up(node_id, schedule, ctx, now, due_at),
           {:ok, rest_specs} <-
             task_timer_specs(node_id, rest, ctx, now, task_ctx(now, due_at, follow_up_at)) do
        specs =
          (first_specs ++ rest_specs)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(&elem(&1, 1))

        {:ok, specs, %{due_at: due_at, follow_up_at: follow_up_at, now: now}}
      end
    end
  end

  defp user_task(graph, node_id, node, ctx, {timer_specs, boundary_jobs, dates}) do
    resolver = AshBpmn.Config.assignment_resolver!()
    instance = ctx[:instance]
    token = ctx[:token]

    # Resolve candidates
    candidate_specs = node["candidates"] || []
    exclusion_specs = node["exclusions"] || []

    # `:decisions` (who decided each completed task in this instance, read once by the advance
    # worker) lets a resolver answer an exclusion such as `who="decided_by:Review_1"`, so a
    # second review can leave out whoever made the first. `:tenant` is the tenant to resolve in.
    # `:routing` is what the token carries: the scalars earlier nodes promoted. A decision can
    # name who decides (a role, the person who asked) and a clause can read it from here, so
    # the answer stays the decision's rather than a second copy of it in the diagram.
    candidate_ctx =
      ctx
      |> Map.take([:subject, :actor, :instance, :task, :assigns, :tenant, :decisions])
      |> Map.put(:routing, current_routing(ctx))

    {:ok, candidates} = resolver.candidates(candidate_specs, candidate_ctx)
    {:ok, exclusions} = resolver.exclusions(exclusion_specs, candidate_ctx)

    # Nobody left after the exclusions is answered by the host, if it implements
    # `no_eligible_candidate/2`; see "A task nobody can act on" in `AshBpmn.AssignmentResolver`.
    {filtered_candidates, unassignable} =
      AshBpmn.AssignmentResolver.settle(
        resolver,
        Enum.reject(candidates, fn c -> c.id in exclusions end),
        %{
          node_id: node_id,
          candidate_specs: candidate_specs,
          exclusion_specs: exclusion_specs,
          candidates: candidates,
          exclusions: exclusions
        },
        candidate_ctx
      )

    user_task_effects(graph, node_id, node, ctx, %{
      instance: instance,
      token: token,
      exclusions: exclusions,
      candidates: filtered_candidates,
      unassignable: unassignable,
      timers: timer_specs,
      jobs: boundary_jobs,
      dates: dates
    })
  end

  defp user_task_effects(_graph, node_id, node, ctx, spec) do
    %{
      instance: instance,
      token: token,
      exclusions: exclusions,
      candidates: filtered_candidates,
      unassignable: unassignable,
      timers: timer_specs,
      jobs: boundary_jobs,
      dates: dates
    } = spec

    # A placeholder key, not a real id: the interpreter is pure, so it cannot
    # know the id the data layer will assign. It labels the task here and the
    # worker swaps in the real id when creating candidates and timers.
    task_ref = Ash.UUID.generate()

    task_attrs = %{
      instance_id: instance.id,
      token_id: token.id,
      node_id: node_id,
      name: node["name"] || node_id,
      status: :open,
      due_at: dates.due_at,
      follow_up_at: dates.follow_up_at,
      # The subtraction above removed their rows; kept with the task as well so an excluded
      # person cannot act through a candidate team they belong to. See `AshBpmn.Candidacy`.
      excluded_principal_ids: exclusions |> Enum.reject(&is_nil/1) |> Enum.uniq()
    }

    candidate_attrs =
      Enum.map(filtered_candidates, fn c ->
        %{principal_type: c.type, principal_id: c.id}
      end)

    effects = [
      # No correlation key and no signature: a user task is not woken by a correlated
      # event, it is woken by someone completing *that task*, which names the token
      # directly. Leaving both nil is what keeps it out of the correlator's query
      # rather than something that needs excluding from it.
      park_token: %{},
      events:
        [event_attrs(ctx, node_id, :task_created, schedule_event_data(dates))] ++
          unassignable_event(ctx, node_id, task_ref, unassignable),
      tasks: [{task_ref, task_attrs}],
      candidates: {task_ref, candidate_attrs},
      timers: {task_ref, timer_specs},
      jobs: boundary_jobs
    ]

    {:ok, effects}
  end

  # ── ash:schedule ─────────────────────────────────────────────────────────

  # The task's due and follow-up dates (DESIGN.md §11.5), resolved once, now, and recorded on
  # the row (`task_deadlines/4` says in which order). With no `due`, the task's completion
  # deadline is its expire timer, so that instant is its due date. Neither date triggers
  # anything by itself.
  #
  # A moment that cannot be resolved is an incident, not a guess: the instance fails at this
  # node with a `:timer_unresolved` event, and nothing retries it, because the same data gives
  # the same answer. A modeller who wants a fallback writes it in the expression.
  defp follow_up(node_id, schedule, ctx, now, due_at) do
    resolve_moment(node_id, "followUp", schedule["follow_up"], now, build_expr_ctx(ctx), %{
      "inserted_at" => now,
      "due_at" => due_at
    })
  end

  defp resolve_moment(_node_id, _attr, nil, _now, _expr_ctx, _task), do: {:ok, nil}

  defp resolve_moment(node_id, attr, moment, now, expr_ctx, task) do
    # `task` is the task being created, and only that: in the step that leaves a completed task
    # the expression context's `task` is the previous task's outcome, which a due date must not
    # read by accident.
    context = Map.put(expr_ctx, "task", Map.reject(task, fn {_k, v} -> is_nil(v) end))

    case AshBpmn.Moment.resolve(moment, now, context) do
      {:ok, instant} ->
        {:ok, instant}

      {:error, reason} ->
        {:error,
         {:incident, :timer_unresolved,
          "ash:schedule #{attr} on #{node_id} #{reason} (#{moment["source"]})",
          %{
            "timer" => "schedule.#{attr}",
            "expression" => moment["source"],
            "reason" => reason
          }}}
    end
  end

  defp expire_instant(timers) do
    Enum.find_value(timers, fn
      {:skip, _args, _due_at} -> nil
      {_worker, args, opts} -> args["kind"] == "expire" && Keyword.get(opts, :scheduled_at)
    end)
  end

  defp explicit_due(node_id, schedule, ctx, now) do
    resolve_moment(node_id, "due", schedule["due"], now, build_expr_ctx(ctx), %{
      "inserted_at" => now
    })
  end

  defp schedule_event_data(%{due_at: nil, follow_up_at: nil}), do: %{}

  defp schedule_event_data(%{due_at: due_at, follow_up_at: follow_up_at, now: now}) do
    %{}
    |> then(&if(due_at, do: Map.put(&1, "due_at", DateTime.to_iso8601(due_at)), else: &1))
    |> then(
      &if(follow_up_at,
        do: Map.put(&1, "follow_up_at", DateTime.to_iso8601(follow_up_at)),
        else: &1
      )
    )
    # A due date already past when the task is created is recorded as it is, and said so: the
    # task starts overdue, which is the truth, and "why was it overdue at once?" has an answer.
    |> then(
      &if(due_at && DateTime.before?(due_at, now),
        do: Map.put(&1, "overdue_on_creation", true),
        else: &1
      )
    )
  end

  # Carries the task's placeholder key, which the worker swaps for the task id it creates in the
  # same step, so the event names the task a host raises its finding against.
  defp unassignable_event(_ctx, _node_id, _task_ref, nil), do: []

  defp unassignable_event(ctx, node_id, task_ref, data) do
    [
      ctx
      |> event_attrs(node_id, :no_eligible_candidate, data)
      |> Map.put(:task_ref, task_ref)
    ]
  end

  # ── intermediateCatchEvent ───────────────────────────────────────────────

  # The token stops here and waits. Today the only thing it waits for is time.
  #
  # Nothing about the wait is held in memory: the token is parked in the database and the wake
  # is an Oban job with a `scheduled_at`. A node restart, a deploy, a week-long outage -- the
  # row and the job both survive them, which is the whole reason a durable wait is not a
  # `Process.send_after/3`.
  defp intermediate_catch_event(graph, node_id, node, ctx) do
    catch_spec = node["catch"] || %{}

    case catch_spec["kind"] do
      "timer" ->
        # The signature is what the correlator filters on, and a timer has no correlated event
        # to be found by -- it is woken by its own job, which names the token. It is set anyway,
        # and deliberately: a parked token with no signature at all is indistinguishable from a
        # user task's, and an operator asking "what is this instance waiting for?" should get an
        # answer from the row rather than from the diagram.
        park = %{
          subscription_signature: "timer:#{node_id}",
          correlation_key: nil
        }

        with {:ok, {job, resolved}} <- timer_catch_job(ctx, node_id, catch_spec) do
          effects = [
            park_token: park,
            events: [
              event_attrs(
                ctx,
                node_id,
                :node_entered,
                %{"waiting_for" => "timer", "due_at" => DateTime.to_iso8601(resolved.due_at)}
                |> put_present("duration", catch_spec["duration"])
                |> put_present("date", catch_spec["date"])
                |> then(&if(resolved.late, do: Map.put(&1, "late", true), else: &1))
              )
            ],
            jobs: [job]
          ]

          _ = graph
          {:ok, effects}
        end

      "message" ->
        message_catch(node_id, catch_spec, ctx)

      "signal" ->
        signal_catch(node_id, catch_spec, ctx)

      "conditional" ->
        conditional_catch(node_id, catch_spec, ctx)

      other ->
        {:error, "intermediate catch event #{node_id} has unsupported kind: #{inspect(other)}"}
    end
  end

  # A message catch parks and arms nothing. There is no job to schedule, because the thing
  # that wakes it is an event elsewhere in the application, and the correlator is what finds
  # it. That is the difference this state was added for: a token with no job is a healthy
  # steady state here, not a symptom.
  #
  # The correlation key is computed once, now, from the subject as it is at this instant, and
  # frozen onto the token. Recomputing at delivery would let a subject edited during the wait
  # silently change what the token is listening for -- a correlation that works or fails
  # depending on when you look.
  defp message_catch(node_id, catch_spec, ctx) do
    expr_ctx = build_expr_ctx(ctx)

    case AshBpmn.Feel.evaluate(catch_spec["correlate"], expr_ctx) do
      {:error, reason} ->
        {:error, "message catch #{node_id}: correlate failed: #{reason}"}

      {:ok, nil} ->
        # A key of null would match every other null key, which is the opposite of
        # correlating. The token cannot park meaningfully, so the branch fails loudly here
        # rather than waiting forever for a message addressed to nobody.
        {:error,
         "message catch #{node_id}: correlate produced null, so this token has no address"}

      {:ok, value} ->
        # The watermark, not the window: an instant events must have occurred at or after to
        # be eligible. Storing the resolved instant rather than the declared minutes means a
        # token that parked an hour ago keeps the window it parked with, rather than one
        # measured from whenever somebody happens to look.
        minutes = catch_spec["lookback_minutes"] || 0

        park = %{
          subscription_signature: message_signature(catch_spec),
          correlation_key: to_string(value),
          lookback_until: if(minutes > 0, do: DateTime.add(DateTime.utc_now(), -minutes, :minute))
        }

        effects = [
          park_token: park,
          jobs: lookback_jobs(ctx, node_id, minutes),
          events: [
            event_attrs(ctx, node_id, :node_entered, %{
              "waiting_for" => "message",
              "resource" => catch_spec["resource"],
              "action" => catch_spec["action"]
            })
          ]
        ]

        {:ok, effects}
    end
  end

  # A signal catch parks with a name and **no correlation key**, and that absence is the whole
  # difference from a message. A message is addressed: one event wakes the one token whose key
  # it matches. A signal is broadcast: one event wakes every token listening for that name, and
  # asking which one it was "for" is a question with no answer.
  #
  # So there is nothing to freeze at park, and nothing that can go null -- which is why this
  # clause is four lines where the message one is thirty.
  defp signal_catch(node_id, catch_spec, ctx) do
    effects = [
      park_token: %{
        subscription_signature: "signal:#{catch_spec["ref"]}",
        correlation_key: nil
      },
      events: [
        event_attrs(ctx, node_id, :node_entered, %{
          "waiting_for" => "signal",
          "signal_ref" => catch_spec["ref"]
        })
      ]
    ]

    {:ok, effects}
  end

  # A conditional catch parks on the subject's own identity. There is no key for a modeller
  # to write: the token waits for *this* subject to become something, so the correlation is
  # the subject id and the arriving event's `record_id` is what it is compared against.
  #
  # The condition is evaluated at delivery, not here. Evaluating it now would answer whether
  # the subject already satisfies it, which is a different question -- BPMN's conditional
  # catch waits for a *change*, and a process that skipped its own wait because the condition
  # happened to hold on arrival would be a surprising thing to draw.
  defp conditional_catch(node_id, catch_spec, ctx) do
    subject_id = ctx[:instance] && ctx[:instance].subject_id

    if subject_id do
      effects = [
        park_token: %{
          subscription_signature: "conditional:#{catch_spec["resource"]}",
          correlation_key: to_string(subject_id)
        },
        events: [
          event_attrs(ctx, node_id, :node_entered, %{
            "waiting_for" => "condition",
            "resource" => catch_spec["resource"]
          })
        ]
      ]

      {:ok, effects}
    else
      # A process about nothing cannot wait for its subject to change. Better to fail where
      # somebody can see it than to park a token whose condition can never be evaluated.
      {:error, "conditional catch #{node_id}: the instance has no subject to watch"}
    end
  end

  # A token with no lookback arms nothing, which is the ordinary case and the default.
  defp lookback_jobs(_ctx, _node_id, 0), do: []

  defp lookback_jobs(ctx, node_id, _minutes) do
    [
      {AshBpmn.Runtime.LookbackWorker,
       %{
         "instance_id" => ctx[:instance].id,
         "token_id" => ctx[:token].id,
         "catch_node_id" => node_id
       }, []}
    ]
  end

  # The coarse key the correlator queries on, and the reason a waiting token is findable
  # without a scan. It pins resource and action only; the correlation key does the rest, and
  # is compared after the index has already narrowed the set.
  @doc false
  def message_signature(catch_spec) do
    "message:#{catch_spec["resource"]}:#{catch_spec["action"] || "*"}"
  end

  # Scheduled from *now*, which is when the token actually arrived. Computing it at compile
  # time would make the delay relative to publication, so every instance of a published
  # definition would fire at the same instant. A moment written as an expression is evaluated
  # now too, against the case as it is at arrival, and recorded as an instant.
  #
  # A catch event is one timer at index 0, fired once.
  defp timer_catch_job(ctx, node_id, catch_spec) do
    now = DateTime.utc_now()

    with {:ok, resolved} <- resolve_timer(catch_spec, node_id, 0, build_expr_ctx(ctx), now) do
      args =
        %{
          "instance_id" => ctx[:instance].id,
          "token_id" => ctx[:token].id,
          "node_id" => node_id,
          "key" => TimerMoment.key(ctx[:token].id, node_id, 0, 1),
          "repetition" => 1,
          "armed_at" => DateTime.to_iso8601(now),
          "due_at" => DateTime.to_iso8601(resolved.due_at)
        }
        |> put_late(resolved)

      {:ok, {{AshBpmn.Runtime.CatchTimerWorker, args, [scheduled_at: resolved.due_at]}, resolved}}
    end
  end

  # ── callActivity ─────────────────────────────────────────────────────────

  # Park, and start the child. The token waits exactly as it would for a message, because
  # from its point of view that is what is happening: something else is going to happen and
  # then it carries on.
  #
  # No correlation key, and no signature the correlator would query. There is nothing to
  # correlate -- the child records which token is waiting for it, so completion is a direct
  # reference rather than a search. A signature would advertise an interest the correlator
  # could match on, which is exactly what must not happen: a call activity is woken by *its*
  # child and by nothing else.
  defp call_activity(node_id, node, ctx) do
    call = node["call_process"] || %{}

    effects = [
      park_token: %{
        subscription_signature: nil,
        correlation_key: nil
      },
      events: [
        event_attrs(
          ctx,
          node_id,
          :node_entered,
          Map.merge(
            %{"waiting_for" => "child_process", "process_key" => call["key"]},
            if(call["version"], do: %{"process_version" => call["version"]}, else: %{})
          )
        )
      ],
      # Effects apply in order, and `with_boundary_timers/4` fills this slot. Before the child
      # starts, so a deadline is armed ahead of anything the child's own first step could do to
      # defuse it: a child that ends at once (an error end event caught on this activity) must
      # find the timer there to cancel.
      jobs: [],
      # `version` is nil for the default `latest` binding, and a pinned one otherwise.
      start_child: %{key: call["key"], version: call["version"], node_id: node_id}
    ]

    {:ok, effects}
  end

  # ── multi-instance ───────────────────────────────────────────────────────

  defp multi_instance_element?(node, ctx) do
    as = get_in(node, ["multi_instance", "as"])
    Map.has_key?(current_routing(ctx), as)
  end

  # One token per element, all at the same node, sharing a fork id.
  #
  # They sit at the *same* node rather than at a synthetic inner one, because inventing a node
  # would put something in the graph that is not on the diagram -- and the diagram is the
  # single artifact. What distinguishes them is the element in `routing`, which is also what
  # the activity reads to know which one it is.
  #
  # An empty collection consumes the token and carries straight on. That is the honest answer:
  # "do this for each of none" is done, and refusing it would make a perfectly ordinary
  # empty-list case a runtime failure.
  defp fan_out(graph, node_id, node, ctx) do
    spec = node["multi_instance"]
    expr_ctx = build_expr_ctx(ctx)

    case AshBpmn.Feel.evaluate(spec["from"], expr_ctx) do
      {:error, reason} ->
        {:error, "multi-instance #{node_id}: collection failed: #{reason}"}

      {:ok, elements} when is_list(elements) ->
        fan_out_elements(graph, node_id, spec, elements, ctx)

      {:ok, nil} ->
        {:error,
         "multi-instance #{node_id}: collection produced null, which is not an empty list " <>
           "-- a path that does not resolve and a list with nothing in it are different facts"}

      {:ok, other} ->
        {:error,
         "multi-instance #{node_id}: collection produced #{inspect(other)}, which is not a list"}
    end
  end

  defp fan_out_elements(graph, node_id, _spec, [], ctx) do
    effects = [
      consume_token: true,
      events: [event_attrs(ctx, node_id, :node_completed, %{"instances" => 0})]
    ]

    {:ok, effects ++ follow_flows(graph, find_outgoing_flows(graph, node_id), ctx)}
  end

  defp fan_out_elements(_graph, node_id, spec, elements, ctx) do
    fork_id = Ash.UUID.generate()
    routing = current_routing(ctx)

    tokens =
      Enum.map(elements, fn element ->
        %{
          instance_id: ctx[:instance].id,
          node_id: node_id,
          status: :active,
          fork_id: fork_id,
          parent_token_id: ctx[:token] && ctx[:token].id,
          routing: Map.put(routing, spec["as"], scalar!(element, node_id))
        }
      end)

    effects = [
      consume_token: true,
      events: [
        event_attrs(ctx, node_id, :node_entered, %{
          "instances" => length(elements),
          "as" => spec["as"]
        })
      ],
      # One effect rather than `tokens:` plus `jobs:`, because the ordinary pairing routes the
      # new token's id through a map keyed by *node id* -- and every instance of a fan-out
      # sits at the same node, so that map collapses to one and the advance worker then
      # resolves the token by node id and finds N of them.
      multi_instance_fan: tokens
    ]

    {:ok, effects}
  end

  # Scalars only, and this is where the rule is enforced rather than merely documented. A
  # token carries routing, not business data; fanning out records would copy the subject's
  # contents onto N tokens and make the process a second source of truth about them.
  defp scalar!(element, _node_id) when is_binary(element) or is_number(element), do: element
  defp scalar!(element, _node_id) when is_boolean(element), do: element
  defp scalar!(%Decimal{} = element, _node_id), do: Decimal.to_string(element)

  defp scalar!(element, node_id) do
    raise "multi-instance #{node_id}: collection element #{inspect(element)} is not a scalar. " <>
            "Fan out ids and let each instance read its own record"
  end

  # ── intermediateThrowEvent ───────────────────────────────────────────────

  # A throw is not a wait. The token passes through in the same advance that emitted the
  # signal, and delivery to whoever was listening happens on the sweep's own schedule -- which
  # is what makes a signal a broadcast rather than a handshake. A throw whose signal nobody
  # catches is the ordinary case, not a failure.
  #
  # The emit is an *effect* rather than a call made here, because the interpreter is pure: it
  # says what should happen and the advance worker is what touches the world.
  defp signal_throw(graph, node_id, node, ctx) do
    signal = node["throw"] || %{}

    effects = [
      consume_token: true,
      emit_signal: %{name: signal["name"], node_id: node_id},
      events: [
        event_attrs(ctx, node_id, :node_completed, %{
          "signal_name" => signal["name"],
          "signal_ref" => signal["ref"]
        })
      ]
    ]

    {:ok, effects ++ follow_flows(graph, find_outgoing_flows(graph, node_id), ctx)}
  end

  # ── boundaryEvent ────────────────────────────────────────────────────────

  # By the time a token is here the interruption has already happened: `BoundaryTimerWorker`
  # cancelled the task, killed the activity's token and minted this one -- or, for an error
  # boundary, the throwing activity's own step consumed its token and minted this one. So this clause is an
  # ordinary "leave by the one outgoing flow", the same shape as a start event -- the boundary
  # is a point on a path, and the compiler guarantees it has exactly one way out.
  defp boundary_event(graph, node_id, _node, ctx) do
    effects = [
      consume_token: true,
      events: [event_attrs(ctx, node_id, :node_entered)]
    ]

    {:ok, effects ++ follow_flows(graph, find_outgoing_flows(graph, node_id), ctx)}
  end

  # ── exclusiveGateway ─────────────────────────────────────────────────────

  defp exclusive_gateway(graph, node_id, _node, ctx) do
    # Routing lives in `AshBpmn.Runtime.Routing` -- one router, shared with the post-task and
    # timer-expiry paths, which each carried their own divergent copy until it was extracted.
    # See that module for what the copies got wrong. The default `fallback: :none` is right
    # here: a gateway that selects nothing is a modelling error and must surface.
    expr_ctx = build_expr_ctx(ctx)

    case Routing.choose(graph, node_id, expr_ctx) do
      {:error, reason} ->
        {:error, "exclusive gateway #{node_id}: #{reason}"}

      {:ok, %{flow: target_flow, nulls: nulls}} ->
        null_events =
          Enum.map(nulls, fn flow ->
            event_attrs(ctx, node_id, :condition_null, %{
              "flow_id" => flow["id"],
              "expression" => AshBpmn.Feel.print(flow["condition"])
            })
          end)

        if target_flow do
          effects =
            [
              consume_token: true,
              events:
                null_events ++
                  [
                    event_attrs(ctx, node_id, :gateway_branch_taken, %{
                      "flow_id" => target_flow["id"],
                      "target_node" => target_flow["to"],
                      "expression" => AshBpmn.Feel.print(target_flow["condition"])
                    })
                  ]
            ] ++ follow_flow(graph, target_flow, ctx)

          {:ok, effects}
        else
          {:error,
           "exclusive gateway #{node_id}: no condition matched and no default flow" <>
             Routing.null_summary(nulls)}
        end
    end
  end

  # ── parallelGateway ─────────────────────────────────────────────────────

  defp parallel_gateway(graph, node_id, _node, ctx) do
    outgoing = find_outgoing_flows(graph, node_id)
    join_info = graph["joins"][node_id]

    if join_info && length(outgoing) <= 1 do
      # This is a join gateway — all siblings have arrived; advance through
      effects =
        [
          events: [event_attrs(ctx, node_id, :node_entered)]
        ] ++ follow_flows(graph, outgoing, ctx)

      {:ok, effects}
    else
      # Fork gateway — mint multiple tokens with a shared fork_id + advance jobs
      fork_id = Ash.UUID.generate()

      fork_effects =
        Enum.flat_map(outgoing, fn flow ->
          target_node_id = flow["to"]

          [
            {:tokens,
             [
               %{
                 instance_id: ctx[:instance].id,
                 node_id: target_node_id,
                 status: :active,
                 fork_id: fork_id,
                 # Each branch carries what the token carried into the fork, as a sequence
                 # flow does: a value promoted before it is read on every branch after it.
                 routing: current_routing(ctx)
               }
             ]},
            {:jobs,
             [{AshBpmn.Runtime.AdvanceWorker, build_advance_args(ctx, target_node_id), []}]}
          ]
        end)

      effects =
        [
          consume_token: true,
          events: [event_attrs(ctx, node_id, :node_entered)]
        ] ++ fork_effects

      {:ok, effects}
    end
  end

  # ── Flow helpers ────────────────────────────────────────────────────────

  defp find_outgoing_flows(graph, node_id), do: Routing.outgoing(graph, node_id)

  defp follow_flows(graph, flows, ctx) do
    Enum.flat_map(flows, &follow_flow(graph, &1, ctx))
  end

  defp follow_flow(graph, flow, ctx), do: enter_node(graph, flow["to"], ctx)

  defp enter_node(graph, target_node_id, ctx) do
    target_node = graph["nodes"][target_node_id]

    if target_node do
      [
        {:tokens,
         [
           %{
             instance_id: ctx[:instance].id,
             node_id: target_node_id,
             status: :active,
             # Routing travels down the graph with the tokens. A signal promoted by a decision
             # node is read by a gateway further on, and there is nowhere else for it to live:
             # the token is the only thing that exists per-branch.
             routing: current_routing(ctx)
           }
         ]},
        {:jobs, [{AshBpmn.Runtime.AdvanceWorker, build_advance_args(ctx, target_node_id), []}]}
      ]
    else
      []
    end
  end

  defp build_advance_args(ctx, node_id) do
    %{
      "instance_id" => ctx[:instance].id,
      "token_id" => ctx[:token].id,
      "node_id" => node_id
    }
  end

  # ── Timer helpers ────────────────────────────────────────────────────────

  # A parked activity's deadlines are armed in the step that parks it, beside whatever jobs the
  # wait itself needs (a receive task's lookback), so a park that rolls back takes its timers
  # with it.
  defp with_boundary_timers({:ok, effects}, graph, node_id, ctx) do
    case boundary_timer_jobs(graph, node_id, ctx, DateTime.utc_now()) do
      {:ok, []} -> {:ok, effects}
      {:ok, jobs} -> {:ok, Keyword.update(effects, :jobs, jobs, &(&1 ++ jobs))}
      {:error, _} = incident -> incident
    end
  end

  defp with_boundary_timers(error, _graph, _node_id, _ctx), do: error

  # One job per boundary attached to this activity, armed at the moment the token arrives.
  #
  # `graph["boundaries"]` is nil on every definition published before boundaries existed, and
  # those snapshots are immutable and still executing -- so the `|| %{}` is required, not
  # defensive habit.
  #
  # The args deliberately avoid the key `"node_id"`. `AdvanceWorker.apply_effects/3` rewrites
  # `args["token_id"]` for any job whose `args["node_id"]` names a token it just created; that
  # is a no-op today because nothing mints a token at the boundary, but it is a rewrite lying
  # in wait for the first change that does, and it would substitute the wrong token into a
  # timer that has no way to notice.
  #
  # A boundary's moment is evaluated in the attached activity's context: the subject as that
  # activity's `ash:load` declares it, the token's routing. Its key is
  # `<token>/<activity>/<boundary id>/<repetition>`.
  defp boundary_timer_jobs(graph, node_id, ctx, now) do
    (graph["boundaries"] || %{})
    |> Map.get(node_id, [])
    # An error boundary has no timer to arm; the activity's own work fires it.
    |> Enum.filter(&get_in(graph, ["nodes", &1, "catch"]))
    |> reduce_ok(fn boundary_id ->
      spec = get_in(graph, ["nodes", boundary_id, "catch"])

      with {:ok, resolved} <-
             resolve_timer(spec, boundary_id, boundary_id, build_expr_ctx(ctx), now) do
        args =
          %{
            "instance_id" => ctx[:instance].id,
            "token_id" => ctx[:token].id,
            "boundary_id" => boundary_id,
            "attached_to" => node_id,
            "interrupting" => get_in(graph, ["nodes", boundary_id, "interrupting"]) != false,
            "repetition" => 1,
            "armed_at" => DateTime.to_iso8601(now)
          }
          |> TimerMoment.cycle_args(resolved)

        key = TimerMoment.key(ctx[:token].id, node_id, boundary_id, args["repetition"])

        # A cycle with every repetition past arms nothing; the worker records the skip.
        {args, due_at} =
          case resolved.due_at do
            nil ->
              {Map.merge(args, %{
                 "skip" => true,
                 "due_at" => DateTime.to_iso8601(resolved.last_due_at)
               }), resolved.last_due_at}

            due_at ->
              {due_args(args, resolved), due_at}
          end

        {:ok,
         {AshBpmn.Runtime.BoundaryTimerWorker, Map.put(args, "key", key),
          [
            scheduled_at: due_at,
            # Tagged so `AshBpmn.Runtime.Oban.cancel_all/1` can find every boundary timer for a
            # token when the task is decided -- the first production caller of a function built
            # for exactly this and until now used only by its own test. The key lets the firing
            # that arms the next repetition replace a copy armed by an earlier delivery of itself.
            meta:
              AshBpmn.Runtime.Oban.timer_meta(%{
                token_id: ctx[:token].id,
                kind: "boundary",
                key: key
              })
          ]}}
      end
    end)
  end

  # A user task's `ash:timer`s, each resolved to its instant now, at task creation.
  #
  # The worker fills in "task_id" and the key once the task row exists. A timer whose moment is
  # past fires at once unless it says `ifPast="skip"`, in which case it is handed over as a
  # `{:skip, args, due_at}` for the worker to record, rather than dropped: "why was nobody
  # reminded?" must still have an answer.
  #
  # `task.inserted_at` is the arming instant: the row is written in this same step. `task_ctx`
  # carries the dates `task_deadlines/4` has resolved so far. Each spec comes back with its
  # position, so the caller can put timers resolved in two passes back in their order.
  #
  # Every timer carries `"armed_at"`, the instant it was first armed. A duration counts from
  # it, and so does a cycle with no start; `AshBpmn.reschedule_timers/2` re-counts from it, so
  # a reschedule with unchanged data moves nothing however late it runs.
  defp task_timer_specs(node_id, timers, ctx, now, task_ctx) do
    expr_ctx = Map.put(build_expr_ctx(ctx), "task", task_ctx)

    reduce_ok(timers, fn {timer, position} ->
      index = timer["index"] || position

      with {:ok, resolved} <- resolve_timer(timer, node_id, index, expr_ctx, now) do
        args =
          %{
            "kind" => timer["kind"],
            "index" => index,
            "repetition" => 1,
            "armed_at" => DateTime.to_iso8601(now)
          }
          |> put_present("signal", timer["signal"])
          |> put_present("until", timer["until"])
          |> TimerMoment.cycle_args(resolved)

        cond do
          # A cycle whose every repetition is already past: all of them are skipped, none armed.
          is_nil(resolved.due_at) ->
            {:ok,
             {position,
              {:skip, Map.put(args, "due_at", DateTime.to_iso8601(resolved.last_due_at)),
               resolved.last_due_at}}}

          resolved.late and timer["if_past"] == "skip" ->
            {:ok, {position, {:skip, due_args(args, resolved), resolved.due_at}}}

          true ->
            {:ok,
             {position,
              {AshBpmn.Runtime.TimerWorker, due_args(args, resolved),
               [scheduled_at: resolved.due_at]}}}
        end
      end
    end)
  end

  # The task being created, and only that: in the step that leaves a completed task the
  # expression context's `task` is the previous task's outcome, which a timer must not read by
  # accident.
  defp task_ctx(now, due_at, follow_up_at),
    do: %{"inserted_at" => now, "due_at" => due_at, "follow_up_at" => follow_up_at}

  # A moment that cannot be resolved is a timer incident: the step that would arm it fails, and
  # the worker marks the instance failed at this node with a `:timer_unresolved` event. It is
  # not retried, because the same data gives the same answer.
  defp resolve_timer(spec, node_id, index, expr_ctx, now) do
    case TimerMoment.resolve(spec, expr_ctx, now) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:error, reason} ->
        {:error,
         {:incident, :timer_unresolved,
          "timer #{index} on #{node_id} could not be resolved: #{reason}",
          %{"node" => node_id, "timer" => index, "reason" => reason}
          |> put_present("expression", TimerMoment.expression_text(spec))}}
    end
  end

  defp due_args(args, resolved) do
    args
    |> Map.put("due_at", DateTime.to_iso8601(resolved.due_at))
    |> put_late(resolved)
  end

  defp put_late(args, %{late: true}), do: Map.put(args, "late", true)
  defp put_late(args, _resolved), do: args

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp reduce_ok(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # ── Expression context ─────────────────────────────────────────────────

  # The context FEEL navigates. Everything is converted through `AshBpmn.Feel.to_feel_value/2`,
  # which turns Ash records into string-keyed maps and -- importantly -- *drops* unloaded and
  # forbidden fields rather than nilling them. A dropped key is a missing path is `null`, which
  # is the honest answer for a value we do not have; and for a field the actor may not read, it
  # is the only safe one, since nilling it would let a hidden value influence routing.
  defp build_expr_ctx(ctx) do
    assigns = AshBpmn.Feel.to_feel_value(ctx[:assigns] || %{})

    %{
      "subject" => AshBpmn.Feel.to_feel_value(ctx[:subject]),
      "task" => Map.get(assigns, "task") || %{},
      # Routing comes off the token, not out of assigns: it is per-branch state that a
      # business rule task promoted onto this token's ancestors, and assigns is per-call.
      "routing" => AshBpmn.Feel.to_feel_value(current_routing(ctx))
    }
    |> Map.merge(assigns)
  end

  # ── Event attrs helper ───────────────────────────────────────────────────

  defp event_attrs(ctx, node_id, kind, extra_data \\ %{}) do
    base = %{
      instance_id: ctx[:instance].id,
      kind: kind,
      node_id: node_id
    }

    base =
      if ctx[:token] do
        Map.put(base, :token_id, ctx[:token].id)
      else
        base
      end

    data = Map.merge(extra_data, ctx[:assigns] || %{})
    Map.put(base, :data, data)
  end
end
