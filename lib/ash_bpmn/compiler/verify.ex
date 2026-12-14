# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Compiler.Verify do
  @moduledoc false

  alias AshBpmn.Compiler.Errors
  alias AshBpmn.Runtime.Interpreter

  @spec verify(map()) :: [map()]
  def verify(graph) do
    errors = []
    nodes = graph["nodes"]
    flows = graph["flows"]
    joins = graph["joins"]

    # 1. Exactly one start event; >=1 end event
    errors = errors ++ verify_start_end(nodes)

    # 2. Reachability: every node reachable from start; every reachable node can reach some end
    errors = errors ++ verify_reachability(graph)

    # 3. Exclusive gateways: >=1 outgoing; exactly one default or all conditioned
    errors = errors ++ verify_exclusive_gateways(nodes, flows)

    # 4. userTask validation (already done in graph build, but verify completeness)
    # 5. serviceTask validation (already done in graph build)
    # These are handled in graph.ex; verify doesn't duplicate

    # 6. Parallel gateway mixed mode rejection
    errors = errors ++ verify_parallel_gateways(nodes, flows, joins)

    # 7. Business rule tasks: a configured resolver, and a decision that exists
    errors = errors ++ verify_business_rule_tasks(nodes)

    # 8. Service and send tasks: when the host's invoker can confirm its action
    #    catalogue, an action that does not exist fails here rather than at runtime
    errors = errors ++ verify_service_task_actions(nodes)

    # 9. Service and send tasks bound with ash:call: the callable ref resolves against
    #    the host's configured domains, and every declared input names an argument of
    #    the callable's action
    errors = errors ++ verify_call_bindings(nodes)

    # 10. Boundary events: attached to a node that exists and can actually be interrupted,
    #     entered only by that interruption, and leaving by exactly one flow.
    errors = errors ++ verify_boundary_events(nodes, flows)

    # 11. Timers that reach people: a remind (or a cycle) needs a task notifier, and an
    #     escalate without a signal needs the resolver's escalate/2 and a notifier.
    errors = errors ++ verify_people_timers(nodes)

    errors
  end

  # Fail closed at publication (DESIGN.md §11.8). A diagram that declares a reminder or an
  # escalation the host has not wired up is refused where a person is looking at it, the
  # lesson of the business rule task's resolver check applied to people. Without it the timer
  # fires on schedule and tells nobody. Definitions already published keep running; their
  # timers write `:notice_undelivered` instead.
  defp verify_people_timers(nodes) do
    notifier = AshBpmn.Config.task_notifier()

    nodes
    |> Enum.sort_by(fn {id, _node} -> id end)
    |> Enum.flat_map(fn {id, node} ->
      node
      |> Map.get("timers", [])
      |> List.wrap()
      |> Enum.with_index()
      |> Enum.flat_map(fn {timer, index} -> people_timer_errors(id, timer, index, notifier) end)
    end)
  end

  defp people_timer_errors(id, %{"kind" => kind} = timer, index, notifier) do
    cond do
      (kind == "remind" or Map.has_key?(timer, "cycle")) and is_nil(notifier) ->
        [
          Errors.error(
            id,
            "'#{id}' has a #{kind} timer (ash:timer #{index + 1}), which tells people, but no " <>
              "task notifier is configured. Set `config :ash_bpmn, task_notifier: " <>
              "MyApp.Bpmn.Notices` (an AshBpmn.TaskNotifier) first; see DESIGN.md §11.7."
          )
        ]

      kind == "escalate" and timer["signal"] in [nil, ""] ->
        escalate_errors(id, index, notifier)

      true ->
        []
    end
  end

  defp people_timer_errors(_id, _timer, _index, _notifier), do: []

  defp escalate_errors(id, index, notifier) do
    resolver = Application.get_env(:ash_bpmn, :assignment_resolver)

    missing =
      [
        !escalates?(resolver) &&
          "the assignment resolver does not implement escalate/2 (whom to add)",
        is_nil(notifier) &&
          "no task notifier is configured (`config :ash_bpmn, task_notifier: ...`)"
      ]
      |> Enum.filter(& &1)

    case missing do
      [] ->
        []

      reasons ->
        [
          Errors.error(
            id,
            "'#{id}' has an escalate timer (ash:timer #{index + 1}) without a signal, but " <>
              Enum.join(reasons, ", and ") <>
              ". Wire both, or give the timer a signal to throw; see DESIGN.md §11.6."
          )
        ]
    end
  end

  defp escalates?(nil), do: false

  defp escalates?(resolver),
    do: Code.ensure_loaded?(resolver) and function_exported?(resolver, :escalate, 2)

  # Publishing a `businessRuleTask` against a decision that does not exist should fail here,
  # where a person is looking at the diagram, rather than at three in the morning on the first
  # instance that reaches the node.
  #
  # This asks the host a question and the host will answer it with a query. That is fine and
  # worth stating plainly, because the surrounding project has a rule that policy checks must
  # never query: the rule is about the per-request authorization path, and publishing is
  # neither per-request nor authorization.
  defp verify_business_rule_tasks(nodes) do
    decision_nodes =
      Enum.filter(nodes, fn {_id, node} -> node["type"] == "businessRuleTask" end)

    case {decision_nodes, AshBpmn.Config.decision_resolver()} do
      {[], _} ->
        []

      {[{id, _node} | _], nil} ->
        [
          Errors.error(
            id,
            "businessRuleTask '#{id}' needs a decision resolver, but none is configured. " <>
              "Set `config :ash_bpmn, decision_resolver: MyApp.Bpmn.Decisions`."
          )
        ]

      {decision_nodes, resolver} ->
        Enum.flat_map(decision_nodes, fn {id, node} ->
          ref = get_in(node, ["decision", "ref"])

          # A resolver that cannot answer `exists?/1` -- because it is unreachable, or the
          # host has not implemented it -- must not silently pass. Publishing an unverifiable
          # reference is the thing this check exists to prevent.
          case safe_exists?(resolver, ref) do
            :ok ->
              []

            {:error, :missing} ->
              [
                Errors.error(
                  id,
                  "businessRuleTask '#{id}' references decision '#{ref}', which does not exist"
                )
              ]

            {:error, reason} ->
              [
                Errors.error(
                  id,
                  "businessRuleTask '#{id}': could not verify decision '#{ref}': #{inspect(reason)}"
                )
              ]
          end
        end)
    end
  end

  defp safe_exists?(resolver, ref) do
    if resolver.exists?(ref), do: :ok, else: {:error, :missing}
  rescue
    e -> {:error, Exception.message(e)}
  end

  # The same publish-time promise the decision check makes, for the action seam. It is
  # opt-in on the host's side: an `ActionInvoker` that exports `exists?(ref) :: boolean`
  # is offering its catalogue for verification, so a diagram cannot ship against an
  # action that does not exist. An invoker without the export is simply not asked --
  # invoking the action is still the only contract it owes the engine.
  defp verify_service_task_actions(nodes) do
    invoker = Application.get_env(:ash_bpmn, :action_invoker)

    if invoker && function_exported?(invoker, :exists?, 1) do
      nodes
      |> Enum.filter(fn {_id, node} -> node["type"] in ["serviceTask", "sendTask"] end)
      |> Enum.flat_map(fn {id, node} ->
        ref = node["action"]
        type = node["type"]

        case safe_action_exists?(invoker, ref) do
          :ok ->
            []

          {:error, :missing} ->
            [
              Errors.error(
                id,
                "#{type} '#{id}' references action '#{ref}', which does not exist"
              )
            ]

          {:error, reason} ->
            [
              Errors.error(
                id,
                "#{type} '#{id}': could not verify action '#{ref}': #{inspect(reason)}"
              )
            ]
        end
      end)
    else
      []
    end
  end

  defp safe_action_exists?(invoker, ref) do
    if invoker.exists?(ref), do: :ok, else: {:error, :missing}
  rescue
    e -> {:error, Exception.message(e)}
  end

  # The publish-time promise for `ash:call`, mirroring the decision check above: a
  # diagram cannot ship against a callable that does not resolve, or against declared
  # inputs the callee would not know what to do with. The resolution is the *same*
  # walk the runtime does (`AshBpmn.Runtime.Interpreter.resolve_callable/1`), so a
  # diagram that verified here is the diagram that executes -- the catalogue is the
  # host's configured domains, and a ref outside them does not exist.
  defp verify_call_bindings(nodes) do
    nodes
    |> Enum.filter(fn {_id, node} -> is_map_key(node, "call") end)
    |> Enum.flat_map(fn {id, node} ->
      call = node["call"]
      ref = call["ref"]
      type = node["type"]

      case Interpreter.resolve_callable(ref) do
        {:ok, %{resource: resource, action: action_name}} ->
          verify_call_inputs(id, type, ref, resource, action_name, node)

        {:error, reason} ->
          [
            Errors.error(
              id,
              "#{type} '#{id}' references callable '#{ref}', which does not exist (#{reason})"
            )
          ]
      end
    end)
  end

  defp verify_call_inputs(id, type, ref, resource, action_name, node) do
    case Ash.Resource.Info.action(resource, action_name) do
      nil ->
        [
          Errors.error(
            id,
            "#{type} '#{id}': could not verify callable '#{ref}': the action is no longer on the resource"
          )
        ]

      action ->
        # Every action type -- generic, create, update, destroy, read -- carries its
        # declared arguments here, so one check covers the lot. Input names arrive from
        # XML as strings; argument names are atoms, and the comparison goes
        # atom-to-string, never the other way.
        argument_names = MapSet.new(action.arguments, &Atom.to_string(&1.name))

        node
        |> Map.get("inputs", [])
        |> Enum.flat_map(fn input ->
          name = input["name"]

          if MapSet.member?(argument_names, name) do
            []
          else
            [
              Errors.error(
                id,
                "#{type} '#{id}' declares input '#{name}', which is not an argument of callable '#{ref}'"
              )
            ]
          end
        end)
    end
  end

  defp verify_start_end(nodes) do
    starts =
      nodes
      |> Enum.filter(fn {_id, n} -> n["type"] == "startEvent" end)

    ends =
      nodes
      |> Enum.filter(fn {_id, n} -> n["type"] == "endEvent" end)

    errors = []

    errors =
      case starts do
        [] ->
          [Errors.error("process", "Process must have exactly one start event") | errors]

        [{_id, _}] ->
          errors

        _multiple ->
          ids = Enum.map_join(starts, ", ", fn {id, _} -> "'#{id}'" end)

          [
            Errors.error(
              "process",
              "Process has multiple start events: #{ids}; exactly one is required"
            )
            | errors
          ]
      end

    errors =
      if ends == [] do
        [Errors.error("process", "Process must have at least one end event") | errors]
      else
        errors
      end

    errors
  end

  defp verify_reachability(graph) do
    nodes = graph["nodes"]
    flows = graph["flows"]
    start = graph["start"]

    errors = []

    # Build adjacency: outgoing from each node
    outgoing =
      flows
      |> Enum.group_by(fn {_fid, f} -> f["from"] end, fn {_fid, f} -> f["to"] end)

    # A boundary event has no incoming flow -- it is entered by its activity being
    # interrupted -- so plain flow adjacency would report every boundary unreachable. The
    # activity-to-boundary edge is folded in here and deliberately NOT written back into
    # `graph["flows"]`: an activity with a real second outgoing flow stops matching
    # `fallback: :single_unconditioned`, and ordinary task completion would then select no
    # flow and raise. This map is local to reachability and nothing else reads it.
    outgoing =
      Enum.reduce(nodes, outgoing, fn
        {id, %{"type" => "boundaryEvent", "attached_to" => attached}}, acc ->
          Map.update(acc, attached, [id], &[id | &1])

        _node, acc ->
          acc
      end)

    # BFS from start to find reachable nodes
    reachable = bfs_reachable(start, outgoing)

    # Check all nodes are reachable
    unreachable =
      nodes
      |> Map.keys()
      |> MapSet.new()
      |> MapSet.difference(reachable)

    errors =
      unreachable
      |> Enum.map(fn id ->
        Errors.error(id, "Node '#{id}' is not reachable from the start event")
      end)
      |> Enum.concat(errors)

    # For each reachable node, check it can reach some end event
    end_nodes =
      nodes
      |> Enum.filter(fn {_id, n} -> n["type"] == "endEvent" end)
      |> Enum.map(fn {id, _} -> id end)
      |> MapSet.new()

    errors =
      reachable
      |> Enum.filter(fn id ->
        # A plain map, not a MapSet: the visited-set is threaded through this recursive
        # call and an Enum.any? closure, and dialyzer's fixpoint widens the MapSet struct
        # enough that the member? call then "breaks opacity" -- a false positive that a
        # map costs nothing to avoid.
        nodes[id]["type"] != "endEvent" and
          not can_reach_end?(id, outgoing, end_nodes, %{})
      end)
      |> Enum.map(fn id ->
        Errors.error(id, "Node '#{id}' cannot reach any end event")
      end)
      |> Enum.concat(errors)

    # Check no unreachable end events (end events with no incoming flows)
    unreachable_ends =
      end_nodes
      |> Enum.filter(fn id -> not MapSet.member?(reachable, id) end)

    errors =
      unreachable_ends
      |> Enum.map(fn id ->
        Errors.error(id, "End event '#{id}' is not reachable from the start event")
      end)
      |> Enum.concat(errors)

    errors
  end

  defp bfs_reachable(start, outgoing) do
    do_bfs([start], outgoing, MapSet.new([start]))
  end

  defp do_bfs([], _outgoing, visited), do: visited

  defp do_bfs([current | rest], outgoing, visited) do
    neighbors = Map.get(outgoing, current, [])

    new_neighbors =
      neighbors
      |> Enum.filter(fn n -> not MapSet.member?(visited, n) end)

    new_visited = Enum.reduce(new_neighbors, visited, &MapSet.put(&2, &1))
    do_bfs(rest ++ new_neighbors, outgoing, new_visited)
  end

  defp can_reach_end?(node_id, outgoing, end_nodes, visited) do
    if Map.has_key?(visited, node_id) do
      false
    else
      visited = Map.put(visited, node_id, true)

      if MapSet.member?(end_nodes, node_id) do
        true
      else
        neighbors = Map.get(outgoing, node_id, [])

        Enum.any?(neighbors, fn n -> can_reach_end?(n, outgoing, end_nodes, visited) end)
      end
    end
  end

  defp verify_exclusive_gateways(nodes, flows) do
    nodes
    |> Enum.filter(fn {_id, n} -> n["type"] == "exclusiveGateway" end)
    |> Enum.flat_map(fn {id, node} ->
      outgoing =
        flows
        |> Enum.filter(fn {_fid, f} -> f["from"] == id end)

      if outgoing == [] do
        [
          Errors.error(
            id,
            "exclusiveGateway '#{id}' must have at least one outgoing sequenceFlow"
          )
        ]
      else
        verify_exclusive_branches(id, node, outgoing)
      end
    end)
  end

  defp verify_exclusive_branches(gw_id, node, outgoing) do
    default_flow = node["default_flow"]

    defaults =
      outgoing
      |> Enum.filter(fn {_fid, f} -> f["condition"] == nil end)

    cond do
      default_flow != nil and length(defaults) > 1 ->
        [
          Errors.error(
            gw_id,
            "exclusiveGateway '#{gw_id}' has a default flow but multiple outgoing flows without conditions"
          )
        ]

      default_flow != nil and length(defaults) == 1 ->
        default_fid = elem(hd(defaults), 0)

        if default_fid != default_flow do
          [
            Errors.error(
              gw_id,
              "exclusiveGateway '#{gw_id}' default attribute '#{default_flow}' does not match the unconditioned flow '#{default_fid}'"
            )
          ]
        else
          # Check the default flow doesn't also have a condition
          if Map.get(node, "default_flow") != nil and
               Enum.any?(outgoing, fn {fid, f} ->
                 fid == default_flow and f["condition"] != nil
               end) do
            [
              Errors.error(
                gw_id,
                "exclusiveGateway '#{gw_id}' default flow '#{default_flow}' must not have a conditionExpression"
              )
            ]
          else
            []
          end
        end

      default_flow == nil and defaults != [] ->
        [
          Errors.error(
            gw_id,
            "exclusiveGateway '#{gw_id}' has outgoing flows without conditions but no default flow; every outgoing flow must have a condition or exactly one must be the default"
          )
        ]

      true ->
        []
    end
  end

  # Everything structural about a boundary event, refused at publish rather than discovered
  # at three in the morning.
  #
  # Where a boundary may attach depends on what fires it.
  #
  # A timer interrupts an activity from outside, while it waits, so it attaches only where the
  # activity's token is *parked*: a user task waiting for a person, a receive task waiting for a
  # message, a call activity waiting for its child. Each of those waits is a row and a scheduled
  # job, never a running one, so the deadline is one more scheduled job and firing it is a
  # compare-and-set on the parked token -- the same claim the wake would have made, so exactly
  # one of them wins.
  #
  # Every other timer attachment is refused, and that is a real limit rather than a first cut. A
  # service task's token is `:executing` inside a running Oban job: Oban cannot interrupt a
  # running job, and an Ash action that has already committed cannot be un-run -- that is
  # compensation, which this library refuses outright. "Interrupting" such an activity would
  # mean killing the token while the work carried on, which is a lie the diagram would be
  # telling.
  #
  # An error is the opposite case. It is thrown by the activity's own work, at the moment that
  # work stops, so nothing is left running to lie about: it attaches to the activities whose
  # work can throw one -- a service or send task's callee, a call activity's child. A user task
  # throws nothing, so an error boundary there could never fire.
  @timer_attachable ~w(userTask receiveTask callActivity)
  @error_attachable ~w(serviceTask sendTask callActivity)

  defp verify_boundary_events(nodes, flows) do
    boundaries = Enum.filter(nodes, fn {_id, node} -> node["type"] == "boundaryEvent" end)

    Enum.flat_map(boundaries, fn {id, node} -> boundary_errors(id, node, nodes, flows) end) ++
      duplicate_catch_errors(boundaries)
  end

  defp boundary_errors(id, node, nodes, flows) do
    ref = node["attached_to"]
    attached = nodes[ref]

    outgoing = Enum.count(flows, fn {_fid, f} -> f["from"] == id end)
    incoming = Enum.filter(flows, fn {_fid, f} -> f["to"] == id end)

    attachment_errors(id, ref, attached, node) ++
      outgoing_errors(id, outgoing) ++
      incoming_errors(id, incoming) ++
      expire_conflict_errors(id, ref, attached, node)
  end

  defp attachment_errors(id, ref, nil, _boundary),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' attaches to '#{ref}', which is not a node in this process"
      )
    ]

  # A multi-instance activity's error boundary belongs to the whole fan-out: one instance's
  # error interrupts all of them, and the join must then not carry the activity on. The
  # fan-out has no way to interrupt its siblings, so the boundary is refused rather than
  # taken by one instance while the rest join and continue past it.
  defp attachment_errors(id, ref, %{"multi_instance" => multi}, %{"error" => _})
       when not is_nil(multi),
       do: [
         Errors.error(
           id,
           "boundaryEvent '#{id}' catches an error on multi-instance activity '#{ref}'. The " <>
             "error would interrupt one instance while the others joined and carried the " <>
             "activity on past it"
         )
       ]

  # A timer boundary belongs to the whole fan-out in the same way. A deadline on each element
  # is what `ash:timers` on the task is for.
  defp attachment_errors(id, ref, %{"type" => type, "multi_instance" => multi}, _timer)
       when type in @timer_attachable and not is_nil(multi),
       do: [
         Errors.error(
           id,
           "boundaryEvent '#{id}' puts a timer on multi-instance activity '#{ref}'. The timer " <>
             "would be for the whole activity, and one element cannot stop the others. Give a " <>
             "user task an ash:timer, or draw the deadline inside the process a call activity starts"
         )
       ]

  defp attachment_errors(_id, _ref, %{"type" => type}, %{"error" => _})
       when type in @error_attachable,
       do: []

  defp attachment_errors(id, _ref, %{"type" => type}, %{"error" => _}),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' catches an error on a #{type}; error boundary events are " <>
          "supported on: #{Enum.join(@error_attachable, ", ")}, the activities whose work " <>
          "can throw one"
      )
    ]

  defp attachment_errors(_id, _ref, %{"type" => type}, _timer) when type in @timer_attachable,
    do: []

  # BPMN attaches boundary events to activities only (BPMN 2.0, 10.5.3), so a deadline on an
  # intermediate message catch is not a drawing this compiler can honour. The receive task is
  # the activity form of the same wait, and it runs on the same code.
  defp attachment_errors(id, ref, %{"type" => "intermediateCatchEvent"}, _timer),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' is attached to intermediateCatchEvent '#{ref}'; boundary " <>
          "events attach to activities, not events. To wait for a message with a deadline, " <>
          "draw the wait as a receiveTask and attach the timer to it"
      )
    ]

  defp attachment_errors(id, _ref, %{"type" => type}, _timer),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' is attached to a #{type}; timer boundary events are " <>
          "supported on: #{Enum.join(@timer_attachable, ", ")}. A task whose work is already " <>
          "running cannot be interrupted without either lying about it or compensating for it"
      )
    ]

  # Two error boundaries on one activity catching the same code would make the route the
  # engine's choice between them rather than the diagram's.
  defp duplicate_catch_errors(boundaries) do
    boundaries
    |> Enum.filter(fn {_id, node} -> is_map(node["error"]) end)
    |> Enum.group_by(fn {_id, node} -> {node["attached_to"], node["error"]["code"]} end)
    |> Enum.flat_map(fn
      {_key, [_one]} ->
        []

      {{ref, code}, many} ->
        ids = many |> Enum.map(&elem(&1, 0)) |> Enum.sort()

        [
          Errors.error(
            hd(ids),
            "boundaryEvents #{Enum.join(ids, ", ")} on '#{ref}' both catch error code " <>
              "'#{code}'; which one an error took would be the engine's choice, not the diagram's"
          )
        ]
    end)
  end

  defp outgoing_errors(_id, 1), do: []

  defp outgoing_errors(id, 0),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' has no outgoing sequenceFlow; the interruption would have " <>
          "nowhere to go"
      )
    ]

  defp outgoing_errors(id, count),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' has #{count} outgoing sequenceFlows; a boundary event is a " <>
          "point on a path, not a gateway. With more than one the branch would be picked by " <>
          "flow-id sort order"
      )
    ]

  defp incoming_errors(_id, []), do: []

  defp incoming_errors(id, [{fid, _f} | _]),
    do: [
      Errors.error(
        id,
        "boundaryEvent '#{id}' has an incoming sequenceFlow '#{fid}'; a boundary event is " <>
          "entered by its activity being interrupted, never by a flow"
      )
    ]

  # An `ash:timer kind="expire"` and an interrupting timer boundary are two different answers
  # to "what happens when this runs out of time", and they route to different places: expire
  # leaves down the task's own flow with `outcome: :expired` for a following gateway to read,
  # the boundary leaves down its own flow with no outcome at all. Whichever fired first would
  # win. Neither can be silently preferred, so carrying both is refused.
  defp expire_conflict_errors(id, ref, %{"type" => "userTask"} = attached, %{"catch" => _}) do
    if Enum.any?(attached["timers"] || [], &(&1["kind"] == "expire")) do
      [
        Errors.error(
          id,
          ~s(boundaryEvent '#{id}' attaches to userTask '#{ref}', which also declares an ) <>
            ~s(ash:timer kind="expire". Both answer "what happens when time runs out" and ) <>
            ~s(they route differently, so whichever fired first would win. Keep one)
        )
      ]
    else
      []
    end
  end

  defp expire_conflict_errors(_id, _ref, _attached, _boundary), do: []

  defp verify_parallel_gateways(nodes, flows, joins) do
    nodes
    |> Enum.filter(fn {_id, n} -> n["type"] == "parallelGateway" end)
    |> Enum.flat_map(fn {id, _node} ->
      incoming =
        flows
        |> Enum.filter(fn {_fid, f} -> f["to"] == id end)

      outgoing =
        flows
        |> Enum.filter(fn {_fid, f} -> f["from"] == id end)

      has_join = length(incoming) > 1
      has_fork = length(outgoing) > 1

      cond do
        has_join and has_fork ->
          [
            Errors.error(
              id,
              "parallelGateway '#{id}' is both a fork (#{length(outgoing)} outgoing) and a join (#{length(incoming)} incoming); mixed parallel gateways are not supported"
            )
          ]

        has_join ->
          # Verify waits_for matches actual incoming flows
          join_entry = Map.get(joins, id, %{"waits_for" => []})
          waits_for = join_entry["waits_for"]
          actual_sources = Enum.map(incoming, fn {_fid, f} -> f["from"] end)

          if Enum.sort(waits_for) != Enum.sort(actual_sources) do
            [
              Errors.error(
                id,
                "parallelGateway '#{id}' joins 'waits_for' does not match actual incoming flows"
              )
            ]
          else
            []
          end

        true ->
          []
      end
    end)
  end
end
