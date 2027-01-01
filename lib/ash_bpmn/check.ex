# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Check do
  @moduledoc """
  A state-space check over a compiled process graph (`AshBpmn.Compiler.Graph`):
  breadth-first over the reachable token markings, with two invariants.

  **Semantics** (fixed here, independent of the engine): tokens live on
  sequence flows. A node is enabled when an incoming flow carries a token; a
  parallel-gateway join (more than one incoming flow) is enabled when *all* of
  them do. Firing consumes the token(s) of the incoming flow(s) — one incoming
  flow per firing when several carry tokens (an exclusive merge), all of them
  for a parallel join — and emits on the outgoing flow(s): one successor
  marking per outgoing flow for an exclusive gateway and for any node whose
  outgoing flows carry conditions, all outgoing flows at once otherwise. An end
  event absorbs. The start event is not fired; its outgoing flows seed the
  first marking.

  A boundary event can fire whenever its activity holds a token, and emits on its
  outgoing flow. An interrupting one takes the activity's token. A
  non-interrupting one leaves it, and fires at most once per token, also when the
  engine would repeat its timer.

  **Invariants**

    * `:deadlock` — a marking with tokens and no enabled node. The witness is
      the shortest firing trace to it (BFS gives shortest), ending at a node
      that holds a token but cannot fire.
    * `:reachability` — a human task (`userTask`) the exploration never fired.
      The witness names the node.

  The verdict is `:violated` with the witnesses, `:bounded` with reason
  `:max_states` when the exploration hits the cap (never a proof), or `:proved`
  when every invariant held over the whole reachable space.

  The read side is the compiled graph (`AshBpmn.Compiler.compile/1`'s `{:ok,
  graph}`) — reuse it rather than re-parsing XML; the binary form is a
  convenience that compiles first.
  """

  alias AshBpmn.Check.Proof

  @default_max_states 10_000
  @default_invariants [:deadlock, :reachability]
  @human_task "userTask"

  @doc """
  Checks `xml_or_graph` (BPMN XML, or the compiled graph map) and returns a
  `AshBpmn.Check.Proof`.

  Options:

    * `:max_states` — the marking cap (default #{@default_max_states});
    * `:invariants` — a subset of `[:deadlock, :reachability]`
      (default: both). None, or one that does not exist, raises
      `ArgumentError`. The search stops at a deadlock, so with
      `:reachability` alone a graph that deadlocks is `:unknown`.
  """
  @spec check(String.t() | map(), keyword()) :: Proof.t()
  def check(xml_or_graph, opts \\ [])

  def check(xml, opts) when is_binary(xml) do
    case AshBpmn.Compiler.compile(xml) do
      {:ok, graph} -> check(graph, opts)
      {:error, errors} -> Proof.unknown("the document does not compile: #{detail(errors)}")
    end
  end

  def check(%{} = graph, opts) when is_map_key(graph, "nodes") do
    invariants = opts |> Keyword.get(:invariants, @default_invariants) |> known!()
    max_states = Keyword.get(opts, :max_states, @default_max_states)

    case graph["start"] do
      nil ->
        Proof.unknown("the graph has no start event")

      start ->
        graph
        |> explore(start, max_states)
        |> judge(invariants)
    end
  end

  # ---- exploration ---------------------------------------------------------------------------

  # BFS: `visited` is the set of marking keys already expanded; the queue holds
  # `{marking, parent key, fired node, depth}`; `acc` carries the parent map
  # (for witnesses), the fired set, the first deadlock and the counters.
  defp explore(graph, start, max_states) do
    flows = graph["flows"] || %{}
    nodes = graph["nodes"] || %{}

    acc = %{
      flows: flows,
      nodes: nodes,
      incoming: index_by(flows, "to"),
      outgoing: index_by(flows, "from"),
      boundaries: graph["boundaries"] || %{},
      max_states: max_states,
      parent: %{},
      fired: MapSet.new(),
      deadlock: nil,
      states: 0,
      edges: 0,
      depth: 0,
      truncated?: false
    }

    seed = Map.new(Enum.frequencies(acc.outgoing[start] || []))

    bfs(%{}, [{seed, nil, nil, 1}], acc)
  end

  # the queue is a plain list, children appended at the end, so the
  # exploration order stays breadth-first
  defp bfs(_visited, [], acc), do: acc

  defp bfs(visited, [entry | rest], acc) do
    {marking, parent_key, fired_node, depth} = entry
    queue = rest
    key = marking_key(marking)

    cond do
      Map.has_key?(visited, key) ->
        bfs(visited, queue, acc)

      # every token absorbed: nothing fires from here and it is not a state
      marking == %{} ->
        bfs(visited, queue, acc)

      true ->
        visited = Map.put(visited, key, true)

        acc =
          acc
          |> Map.put(
            :parent,
            if(parent_key,
              do: Map.put(acc.parent, key, {parent_key, fired_node}),
              else: acc.parent
            )
          )
          |> Map.update(:fired, MapSet.new(), fn seen ->
            if fired_node, do: MapSet.put(seen, fired_node), else: seen
          end)
          |> Map.put(:depth, max(acc.depth, depth))
          |> Map.put(:states, acc.states + 1)

        case deadlock(marking, acc) do
          nil ->
            children = successors(marking, acc)
            distinct = children |> Map.new(fn {m, _} -> {marking_key(m), true} end) |> map_size()

            acc = %{acc | edges: acc.edges + distinct}

            queue = queue ++ Enum.map(children, fn {m, node} -> {m, key, node, depth + 1} end)

            if acc.states >= acc.max_states do
              %{acc | truncated?: true}
            else
              bfs(visited, queue, acc)
            end

          stuck_node ->
            %{acc | deadlock: {marking, stuck_node}}
        end
    end
  end

  # ---- marking algebra -----------------------------------------------------------------------

  defp marking_key(marking), do: marking |> Enum.map(fn {f, n} -> [f, n] end) |> Enum.sort()

  defp has_tokens?(marking), do: Enum.any?(marking, fn {_f, n} -> n > 0 end)

  # the first (id-sorted) node that holds a token but cannot fire
  defp deadlock(marking, acc) do
    if has_tokens?(marking) and enabled_nodes(marking, acc) == [] do
      acc.nodes
      |> Map.keys()
      |> Enum.sort()
      |> Enum.find(fn id -> holds_token?(id, marking, acc) and not enabled?(id, marking, acc) end)
    end
  end

  defp holds_token?(id, marking, acc) do
    Enum.any?(acc.incoming[id] || [], fn f -> (marking[f] || 0) > 0 end)
  end

  defp enabled_nodes(marking, acc) do
    acc.nodes
    |> Map.keys()
    |> Enum.filter(fn id -> holds_token?(id, marking, acc) and enabled?(id, marking, acc) end)
  end

  defp enabled?(id, marking, acc) do
    incoming = acc.incoming[id] || []

    if parallel_join?(id, acc) do
      incoming != [] and Enum.all?(incoming, fn f -> (marking[f] || 0) > 0 end)
    else
      Enum.any?(incoming, fn f -> (marking[f] || 0) > 0 end)
    end
  end

  defp parallel_join?(id, acc) do
    acc.nodes[id]["type"] == "parallelGateway" and length(acc.incoming[id] || []) > 1
  end

  # The successor markings of `marking`, each tagged with the node whose firing
  # produced it.
  defp successors(marking, acc) do
    Enum.flat_map(enabled_nodes(marking, acc), fn node ->
      completions(node, marking, acc) ++ boundary_firings(node, marking, acc)
    end)
  end

  defp completions(node, marking, acc) do
    for consumed <- consumed_sets(node, marking, acc), emit <- emit_sets(node, acc) do
      next = Enum.reduce(consumed, marking, &consume(&2, node, &1, acc))
      {put_tokens(next, emit), node}
    end
  end

  defp boundary_firings(node, marking, acc) do
    for boundary <- acc.boundaries[node] || [],
        flow <- acc.incoming[node] || [],
        left <- boundary_leaves(boundary, node, flow, marking, acc) do
      {put_tokens(left, acc.outgoing[boundary] || []), boundary}
    end
  end

  # What `boundary` leaves of `marking` when it fires for a token on `flow`: none
  # when it cannot. A non-interrupting one leaves the token where it is, so the
  # marking counts the tokens it has fired for, under `{:fired, boundary, flow}`.
  # Without that it would fire for ever.
  defp boundary_leaves(boundary, node, flow, marking, acc) do
    tokens = Map.get(marking, flow, 0)
    fired = {:fired, boundary, flow}

    cond do
      tokens == 0 -> []
      acc.nodes[boundary]["interrupting"] != false -> [consume(marking, node, flow, acc)]
      Map.get(marking, fired, 0) < tokens -> [put_tokens(marking, [fired])]
      true -> []
    end
  end

  # Takes a token of `node` off `flow`, with what is recorded of its boundaries.
  defp consume(marking, node, flow, acc) do
    fired = for boundary <- acc.boundaries[node] || [], do: {:fired, boundary, flow}
    Enum.reduce([flow | fired], marking, &take_token(&2, &1))
  end

  defp consumed_sets(node, marking, acc) do
    incoming = acc.incoming[node] || []

    if parallel_join?(node, acc) do
      [incoming]
    else
      incoming |> Enum.filter(fn f -> (marking[f] || 0) > 0 end) |> Enum.map(&[&1])
    end
  end

  defp emit_sets(node, acc) do
    node_type = acc.nodes[node]["type"]
    outgoing = acc.outgoing[node] || []

    cond do
      node_type == "endEvent" ->
        [[]]

      node_type == "exclusiveGateway" ->
        Enum.map(outgoing, &[&1])

      length(outgoing) > 1 and Enum.any?(outgoing, fn f -> acc.flows[f]["condition"] end) ->
        Enum.map(outgoing, &[&1])

      true ->
        [outgoing]
    end
  end

  defp take_token(marking, flow) do
    case marking[flow] do
      1 -> Map.delete(marking, flow)
      n when is_integer(n) and n > 1 -> Map.put(marking, flow, n - 1)
      _ -> marking
    end
  end

  defp put_tokens(marking, flows),
    do: Enum.reduce(flows, marking, &Map.update(&2, &1, 1, fn n -> n + 1 end))

  defp index_by(flows, key) do
    flows
    |> Enum.group_by(fn {_id, f} -> f[key] end, fn {id, _f} -> id end)
  end

  # ---- verdicts ------------------------------------------------------------------------------

  # A misspelt invariant would be proved of every graph.
  defp known!([_ | _] = invariants) do
    case invariants -- @default_invariants do
      [] -> invariants
      unknown -> raise ArgumentError, "unknown invariants: #{inspect(unknown)}"
    end
  end

  defp known!(other) do
    raise ArgumentError,
          "invariants must be a non-empty list of #{inspect(@default_invariants)}, " <>
            "got: #{inspect(other)}"
  end

  defp judge(acc, invariants) do
    stats = %{states: acc.states, edges: acc.edges, depth: acc.depth}

    cond do
      acc.truncated? ->
        Proof.bounded(:max_states, stats)

      acc.deadlock != nil and :deadlock in invariants ->
        {marking, stuck_node} = acc.deadlock

        [
          %{
            invariant: :deadlock,
            witness: witness(acc, marking_key(marking)) ++ [stuck_node],
            detail:
              "marking #{inspect(marking)} has tokens and no enabled node; " <>
                "'#{stuck_node}' cannot fire"
          }
        ]
        |> Proof.violated(stats)

      acc.deadlock != nil ->
        Proof.unknown(
          "the search stopped at a deadlock, so what is reachable past it is not known; " <>
            "check :deadlock too"
        )

      reachability_violations(acc, invariants) != [] ->
        Proof.violated(reachability_violations(acc, invariants), stats)

      true ->
        Proof.proved(stats)
    end
  end

  defp reachability_violations(acc, invariants) do
    if :reachability in invariants do
      for {id, node} <- acc.nodes,
          node["type"] == @human_task,
          id not in acc.fired do
        %{
          invariant: :reachability,
          witness: [id],
          detail:
            "human task '#{id}' is never fired: no reachable marking enables it" <>
              if(Enum.empty?(acc.incoming[id] || []),
                do: " (it has no incoming sequence flow)",
                else: ""
              )
        }
      end
    else
      []
    end
  end

  # the shortest firing trace to `key`, from the BFS parents
  defp witness(acc, key) do
    acc.parent
    |> trace(key)
    |> Enum.reverse()
  end

  defp trace(_parent, nil), do: []

  defp trace(parent, key) do
    case parent[key] do
      {prev, node} -> [node | trace(parent, prev)]
      nil -> []
    end
  end

  defp detail(errors), do: Enum.map_join(errors, "; ", &"#{&1[:path]}: #{&1[:message]}")
end
