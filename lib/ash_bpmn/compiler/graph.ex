# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Compiler.Graph do
  @moduledoc false

  alias AshBpmn.Compiler.Errors
  alias AshBpmn.Compiler.Timer
  alias AshBpmn.Compiler.Xml

  @spec build(map()) :: {:ok, map()} | {:error, [map()]}
  def build(process, declarations \\ %{errors: %{}, signals: %{}}) do
    errors = []
    process_id = process.id || ""

    # Check isExecutable
    errors =
      if process.is_executable == "true" do
        errors
      else
        [Errors.error(process_id, "isExecutable must be true") | errors]
      end

    # Collect all nodes and flows
    nodes_xml = Xml.collect_all_nodes(process.xml)
    flows_xml = Xml.collect_all_flows(process.xml)

    # Check for unsupported elements
    {supported_nodes, unsupported_errors} = filter_supported_nodes(nodes_xml)
    errors = errors ++ unsupported_errors

    # Check for unsupported non-flow elements (catch anything not in our subset)
    # We look for children of the process that are not our supported types,
    # not sequenceFlow, and not DI
    errors = errors ++ check_unsupported_process_children(process.xml, supported_nodes, flows_xml)

    # Check the children of supported nodes: a construct nested *inside* a node
    # we support changes what that node means (a timerEventDefinition turns a
    # none-start into a timed start), so an unimplemented one must refuse the
    # publish rather than execute as if it were not there.
    errors = errors ++ check_node_children(supported_nodes)

    # Build nodes map
    {nodes, node_errors} = build_nodes(supported_nodes, declarations)
    errors = errors ++ node_errors

    # Build flows map
    {flows, flow_errors} = build_flows(flows_xml, nodes)
    errors = errors ++ flow_errors

    {recurrence, recurrence_errors} = build_recurrence(process_id, process.xml)
    errors = errors ++ recurrence_errors

    if errors != [] do
      {:error, Enum.reverse(errors)}
    else
      # Determine start and build joins for parallel gateways
      start_node = find_start(nodes)
      joins = build_joins(nodes, flows)
      boundaries = build_boundaries(nodes)

      graph = %{
        "process_id" => process_id,
        "start" => start_node,
        "nodes" => nodes,
        "flows" => flows,
        "joins" => joins,
        "boundaries" => boundaries,
        # Conditions are stored as source text so an in-flight instance keeps
        # evaluating across engine upgrades -- but *which* engine validated
        # them at publish time is a fact about the definition, stamped here so
        # the upgrade is visible in the snapshot rather than silent.
        "feel_engine" => %{
          "name" => "boxic_feel",
          "version" => engine_version(:boxic_feel)
        }
      }

      {:ok, maybe_put_recurrence(graph, recurrence)}
    end
  end

  # `ash:recurrence` on the process says the process runs again and again for the same thing,
  # and that a new run replaces the earlier one still open for it:
  #
  #     <bpmn2:process id="Process_daily" isExecutable="true">
  #       <bpmn2:extensionElements>
  #         <ash:recurrence key="subject.owner_id" mode="supersede"/>
  #       </bpmn2:extensionElements>
  #
  # `key` is FEEL over the subject, evaluated once at start; two runs of the process with the
  # same key are runs of one recurring thing. `mode` is required and `supersede` is the only
  # mode: a declaration that does not say what it does would be read two ways. A process that
  # declares nothing compiles to the graph it always did.
  @recurrence_attrs ~w(key mode)
  @recurrence_modes ~w(supersede)

  defp build_recurrence(process_id, process_xml) do
    ext = Xml.find_extension_elements(process_xml)

    case Xml.find_ash_elements(ext, "recurrence") do
      [] ->
        {nil, []}

      [_, _ | _] ->
        {nil,
         [Errors.error(process_id, "process '#{process_id}' has more than one ash:recurrence")]}

      [recurrence] ->
        recurrence_config(process_id, recurrence)
    end
  end

  defp recurrence_config(process_id, recurrence) do
    key = Xml.element_attr(recurrence, "key")
    mode = Xml.element_attr(recurrence, "mode")

    unknown =
      recurrence
      |> Xml.element_attrs()
      |> Enum.map(fn {name, _} -> name |> String.split(":") |> List.last() end)
      |> Enum.reject(&(&1 in @recurrence_attrs))

    cond do
      unknown != [] ->
        {nil,
         [
           Errors.error(
             process_id,
             "ash:recurrence on '#{process_id}' has unknown attribute(s) " <>
               Enum.join(unknown, ", ") <> "; it takes key and mode"
           )
         ]}

      blank?(key) ->
        {nil,
         [Errors.error(process_id, "ash:recurrence on '#{process_id}' has no key expression")]}

      String.trim(mode || "") not in @recurrence_modes ->
        {nil,
         [
           Errors.error(
             process_id,
             ~s(ash:recurrence on '#{process_id}' needs mode="supersede", got ) <> inspect(mode)
           )
         ]}

      true ->
        case AshBpmn.Feel.compile(key) do
          {:ok, stored} ->
            {%{"key" => stored, "mode" => String.trim(mode)}, []}

          {:error, reason} ->
            {nil,
             [
               Errors.error(
                 process_id,
                 "ash:recurrence key on '#{process_id}' is not valid FEEL: #{reason}"
               )
             ]}
        end
    end
  end

  defp maybe_put_recurrence(graph, nil), do: graph
  defp maybe_put_recurrence(graph, recurrence), do: Map.put(graph, "recurrence", recurrence)

  # Mirrors how ash_decisions stamps its engines: the OTP app version at the
  # time of the build, or "unknown" when the app cannot be introspected.
  defp engine_version(app) do
    case Application.spec(app, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  defp filter_supported_nodes(nodes_xml) do
    {supported, unsupported} =
      Enum.split_with(nodes_xml, fn node ->
        Xml.supported_node_type?(Xml.node_type(node))
      end)

    unsupported_errors =
      Enum.map(unsupported, fn node ->
        id = Xml.element_attr(node, "id") || "unknown"
        type = Xml.node_type(node)

        Errors.error(
          id,
          "Node '#{id}' of type '#{type}' is not supported; the executable subset is: #{Xml.supported_subset_message()}"
        )
      end)

    {supported, unsupported_errors}
  end

  # ── Unsupported-construct classification ─────────────────────────────────
  #
  # The compiler is honest about what it does not implement. Constructs nested
  # in a document fall into three classes:
  #
  #   * *Benign* -- consumed by the engine (`incoming`/`outgoing`,
  #     `extensionElements`, `conditionExpression`) or carrying no execution
  #     semantics to lose (`documentation`, `laneSet`, annotations, host
  #     extensions under foreign namespaces). Ignored, deliberately.
  #   * *Known-and-unimplemented* -- BPMN constructs with execution semantics
  #     (event definitions, loop characteristics, data IO, unimplemented
  #     activity and gateway kinds). These get an explicit "not supported"
  #     refusal, because executing the node as if the construct were absent
  #     would publish a process that means something else than it says.
  #   * *Unrecognized* -- anything else in the BPMN namespace. Also refused;
  #     the message says so rather than pretending the element was understood.

  @benign_process_children MapSet.new(
                             Xml.supported_node_types() ++
                               ~w(sequenceFlow extensionElements documentation laneSet textAnnotation group association auditing monitoring)
                           )

  # Children of a supported flow node. `incoming`/`outgoing` are the standard
  # serialization of the flow references -- flows are collected from
  # `sequenceFlow` elements, so these are redundant, but every bpmn-js document
  # carries them and they say nothing the flows do not.
  @benign_node_children MapSet.new(~w(incoming outgoing documentation extensionElements))

  # Event definitions the compiler implements, and the node types they may legally sit on.
  # Keyed both ways round on purpose: a `terminateEventDefinition` is meaningful on an end
  # event and meaningless on a start event, and accepting it anywhere would let a diagram
  # carry a marker the engine ignores -- which is the failure mode the unsupported-child
  # check exists to prevent, arriving through the door marked "supported".
  @implemented_event_definitions %{
    "terminateEventDefinition" => ["endEvent"],
    "timerEventDefinition" => ["intermediateCatchEvent", "boundaryEvent"],
    "errorEventDefinition" => ["endEvent", "boundaryEvent"],
    "messageEventDefinition" => ["intermediateCatchEvent"],
    "signalEventDefinition" => ["intermediateCatchEvent", "intermediateThrowEvent"],
    "conditionalEventDefinition" => ["intermediateCatchEvent"]
  }

  @known_unimplemented MapSet.new(~w(
    timerEventDefinition messageEventDefinition conditionalEventDefinition
    errorEventDefinition escalationEventDefinition
    compensationEventDefinition cancelEventDefinition
    linkEventDefinition standardLoopCharacteristics
    dataInputAssociation dataOutputAssociation dataStore dataStoreReference
    ioSpecification dataInput dataOutput inputSet outputSet property
    dataObject dataObjectReference resourceRole performer humanPerformer
    potentialOwner correlationSubscription supports
    subProcess adHocSubProcess transaction
    scriptTask manualTask task
    complexGateway eventBasedGateway
  ))

  defp check_unsupported_process_children(process_xml, _supported_nodes, _flows_xml) do
    # Get all direct children of the process
    process_xml
    |> Xml.get_element_children()
    |> Enum.flat_map(fn child ->
      # Normalize *before* classifying: `<bpmn:subProcess>` and
      # `<bpmn2:subProcess>` are the same element and must refuse the same way.
      normalized = Xml.normalize_name(Xml.local_name(child))
      id = Xml.element_attr(child, "id") || "unknown"

      cond do
        Xml.di_element?(normalized) ->
          []

        normalized in @benign_process_children ->
          []

        bpmn_prefixed_or_bare?(Xml.local_name(child)) ->
          [unsupported_process_child_error(id, normalized)]

        true ->
          # Foreign *namespace* only -- a prefixed name under something that is not BPMN.
          # Hosts carry their own vocabularies here (`ash:`, `camunda:`, `zeebe:`) and those
          # are not the compiler's to rule on.
          #
          # This used to read `Xml.bpmn_prefixed?` and treat a bare name as foreign, which was
          # exactly backwards. `Xml.parse/1` scans without `:namespace_conform`, so a document
          # binding BPMN as its *default* namespace writes `<subProcess>` with no prefix, and
          # every such element fell through here unrefused. That is not merely "ignored": the
          # node collector uses a `//` xpath, so any supported node inside a bare subprocess is
          # hoisted and compiled as a direct child of the process, with the subprocess boundary
          # silently erased. A prefixed `<bpmn:subProcess>` could never do that, because this
          # check refused it first.
          #
          # The one case this now gets wrong is a child that re-declares a default xmlns onto
          # itself (`<thing xmlns="urn:vendor">`), which reads as bare and is refused. No BPMN
          # tool writes that, and without `:namespace_conform` there is nothing to tell it
          # apart -- so it is accepted as the price of closing the hole.
          []
      end
    end)
  end

  defp unsupported_process_child_error(id, normalized) do
    subset = Xml.supported_subset_message()

    if MapSet.member?(@known_unimplemented, normalized) do
      Errors.error(
        id,
        "Node '#{id}' of type '#{normalized}' is not supported; the executable subset is: #{subset}"
      )
    else
      Errors.error(
        id,
        "Unknown BPMN element '#{normalized}' (id '#{id}'); the executable subset is: #{subset}"
      )
    end
  end

  # `ash:load` names the relationships and calculations this node's expressions need on the
  # subject:
  #
  #     <ash:load>
  #       <ash:path name="customer"/>
  #       <ash:path name="invoices.total"/>
  #     </ash:load>
  #
  # The subject is read live on every advance, which is what keeps the process from becoming
  # a second source of truth about the domain. The cost of that is a starved context: an
  # unloaded relationship is a missing path, and a missing path is FEEL `null`, so
  # `customer.tier = "gold"` was quietly never true rather than an error. Declaring the load
  # ends the choice between loading everything for every node and hand-writing conditions
  # around a context that cannot answer.
  #
  # Loading stays *strict*, and unloaded paths keep reading as null. That is deliberate: a
  # node declares what it needs, and a path it did not declare is still honestly unavailable
  # rather than silently fetched because some other node asked for it.
  defp build_load(id, node) do
    ext = Xml.find_extension_elements(node)

    case Xml.find_ash_elements(ext, "load") do
      [] ->
        {:ok, []}

      [_, _ | _] ->
        {:error, Errors.error(id, "node '#{id}' has more than one ash:load")}

      [load] ->
        paths =
          load
          |> Xml.get_element_children()
          |> Enum.filter(&(Xml.normalize_name(Xml.local_name(&1)) == "path"))
          |> Enum.map(&Xml.element_attr(&1, "name"))

        cond do
          paths == [] ->
            {:error,
             Errors.error(id, "ash:load on '#{id}' declares no ash:path, so it loads nothing")}

          Enum.any?(paths, &blank?/1) ->
            {:error, Errors.error(id, "ash:load on '#{id}' has an ash:path with no name")}

          true ->
            {:ok, Enum.map(paths, &String.trim/1)}
        end
    end
  end

  defp maybe_put_load(config, []), do: config
  defp maybe_put_load(config, load), do: Map.put(config, "load", load)

  # `multiInstanceLoopCharacteristics` runs an activity once per element of a list:
  #
  #     <bpmn2:serviceTask id="Notify">
  #       <bpmn2:multiInstanceLoopCharacteristics isSequential="false">
  #         <ash:collection from="subject.referral_ids" as="referral_id"/>
  #       </bpmn2:multiInstanceLoopCharacteristics>
  #     </bpmn2:serviceTask>
  #
  # The collection is a FEEL expression over the subject and **must yield scalars**, which is
  # the one rule worth arguing. A token carries routing, not business data, so fanning out
  # records would put the subject's contents on N tokens and make the process a second source
  # of truth about them -- the thing the live-subject read exists to prevent. Yielding ids and
  # letting each instance read its own record keeps that line intact, and it is also what
  # makes a fan-out survivable: the records may change while the branches run.
  #
  # `as` names where the element lands in `routing`, so the activity's own expressions and any
  # following gateway read it as ordinary FEEL.
  defp build_multi_instance(id, node, type) do
    characteristics =
      node
      |> Xml.get_element_children()
      |> Enum.find(
        &(Xml.normalize_name(Xml.local_name(&1)) == "multiInstanceLoopCharacteristics")
      )

    cond do
      is_nil(characteristics) ->
        {:ok, nil}

      type not in ["serviceTask", "sendTask", "businessRuleTask", "userTask", "callActivity"] ->
        {:error,
         Errors.error(
           id,
           "multiInstanceLoopCharacteristics on a #{type}; it is supported on activities " <>
             "only. A gateway or an event run once per element is not a shape BPMN defines"
         )}

      true ->
        build_multi_instance_spec(id, characteristics)
    end
  end

  defp build_multi_instance_spec(id, characteristics) do
    collection =
      characteristics
      |> Xml.get_element_children()
      |> Enum.find(&(Xml.normalize_name(Xml.local_name(&1)) == "collection"))

    sequential? = Xml.element_attr(characteristics, "isSequential") in ["true", "1"]

    cond do
      sequential? ->
        {:error,
         Errors.error(
           id,
           "multi-instance '#{id}' is sequential, which is not supported. Sequential " <>
             "execution is a loop, and a loop whose body can wait for a person needs a " <>
             "cursor on the token that parallel fan-out does not"
         )}

      is_nil(collection) ->
        {:error,
         Errors.error(
           id,
           "multi-instance '#{id}' has no ash:collection, so nothing says what it runs once " <>
             "per element of"
         )}

      blank?(Xml.element_attr(collection, "from")) ->
        {:error, Errors.error(id, "ash:collection on '#{id}' has no from expression")}

      blank?(Xml.element_attr(collection, "as")) ->
        {:error,
         Errors.error(
           id,
           "ash:collection on '#{id}' has no `as`, so each instance would have no name for " <>
             "the element it is running for"
         )}

      true ->
        case AshBpmn.Feel.compile(Xml.element_attr(collection, "from")) do
          {:ok, stored} ->
            {:ok,
             %{
               "from" => stored,
               "as" => String.trim(Xml.element_attr(collection, "as")),
               "sequential" => false
             }}

          {:error, reason} ->
            {:error,
             Errors.error(id, "ash:collection on '#{id}' has an invalid expression: #{reason}")}
        end
    end
  end

  # Every direct child of a supported node -- and every direct child of that
  # node's `extensionElements` -- must be something the compiler implements.
  # The ash: vocabulary inside extensionElements is parsed by the node config
  # builders (which do their own unknown-element refusals); anything else in
  # the BPMN namespace would silently change the node's meaning.
  defp check_node_children(nodes_xml) do
    Enum.flat_map(nodes_xml, fn node ->
      id = Xml.element_attr(node, "id") || "unknown"
      type = Xml.node_type(node)

      direct = Xml.get_element_children(node)

      inside_extensions =
        direct
        |> Enum.filter(&(Xml.normalize_name(Xml.local_name(&1)) == "extensionElements"))
        |> Enum.flat_map(&Xml.get_element_children/1)

      Enum.flat_map(direct, &node_child_error(id, type, &1, :direct)) ++
        Enum.flat_map(inside_extensions, &node_child_error(id, type, &1, :extensions))
    end)
  end

  # Classifies one child of a supported node. `:direct` children and children
  # of the node's `extensionElements` differ in where foreign content may sit:
  # extensionElements is *the* place hosts put their own extensions (foreign
  # and bare names there are left to the config parsers), while directly under
  # a node only the known-inert serialization elements are allowed -- a bare
  # or BPMN-prefixed child there is BPMN content and must be recognized.
  defp node_child_error(id, type, child, placement) do
    raw = Xml.local_name(child)
    normalized = Xml.normalize_name(raw)

    bpmn? =
      case placement do
        :direct -> bpmn_prefixed_or_bare?(raw)
        :extensions -> Xml.bpmn_prefixed?(raw)
      end

    cond do
      placement == :direct and normalized in @benign_node_children ->
        []

      not bpmn? ->
        []

      # Implemented, and not an event definition -- it is a loop characteristic, so it has no
      # entry in the definitions map and would otherwise fall through to "unrecognized".
      normalized == "multiInstanceLoopCharacteristics" ->
        []

      Map.has_key?(@implemented_event_definitions, normalized) ->
        if type in @implemented_event_definitions[normalized] do
          []
        else
          # Deliberately not "meaningless". A timer *start* event is perfectly good BPMN that
          # this engine does not implement, while a terminate marker on a start event is not
          # BPMN at all -- and the compiler has no business ruling on which is which. What it
          # can say truthfully in both cases is where the marker is supported, which is also
          # the thing the modeller needs in order to redraw it.
          [
            Errors.error(
              id,
              "#{type} '#{id}' has a '#{normalized}', which is not supported there; " <>
                "#{normalized} is supported on: " <>
                Enum.join(@implemented_event_definitions[normalized], ", ")
            )
          ]
        end

      MapSet.member?(@known_unimplemented, normalized) ->
        [
          Errors.error(
            id,
            "#{type} '#{id}' has a '#{normalized}' child, which is not supported; " <>
              "the node would execute as if it were not there"
          )
        ]

      true ->
        [
          Errors.error(
            id,
            "#{type} '#{id}' has an unrecognized BPMN child '#{normalized}'"
          )
        ]
    end
  end

  # A BPMN-namespace name: explicitly prefixed with bpmn2:/bpmn:, or bare (a
  # document using BPMN as its default namespace).
  defp bpmn_prefixed_or_bare?("bpmn2:" <> _), do: true
  defp bpmn_prefixed_or_bare?("bpmn:" <> _), do: true
  defp bpmn_prefixed_or_bare?(name), do: not String.contains?(name, ":")

  @doc false
  def definitions_warnings(doc, process, graph) do
    siblings = Xml.definitions_siblings(doc)

    if siblings == [] do
      []
    else
      referenced_ids =
        graph["nodes"]
        |> Map.keys()
        |> Enum.concat([process.id])
        |> MapSet.new()

      message_flow_warnings(siblings, referenced_ids) ++
        participant_warnings(siblings, referenced_ids)
    end
  end

  defp message_flow_warnings(siblings, referenced_ids) do
    siblings
    |> Xml.descendants("messageFlow")
    |> Enum.filter(fn flow ->
      Enum.any?(["sourceRef", "targetRef"], fn attr ->
        ref = Xml.element_attr(flow, attr)
        ref != nil and MapSet.member?(referenced_ids, ref)
      end)
    end)
    |> Enum.map(fn flow ->
      id = Xml.element_attr(flow, "id") || "unknown"

      Errors.error(
        id,
        "messageFlow '#{id}' connects to this process; message flows are not executed " <>
          "and have been ignored"
      )
    end)
  end

  defp participant_warnings(siblings, referenced_ids) do
    siblings
    |> Xml.descendants("participant")
    |> Enum.filter(fn participant ->
      ref = Xml.element_attr(participant, "processRef")
      ref != nil and MapSet.member?(referenced_ids, ref)
    end)
    |> Enum.map(fn participant ->
      id = Xml.element_attr(participant, "id") || "unknown"

      Errors.error(
        id,
        "participant '#{id}' references this process; collaborations are not executed " <>
          "and have been ignored"
      )
    end)
  end

  defp build_nodes(nodes_xml, declarations) do
    nodes =
      nodes_xml
      |> Enum.map(fn node -> build_node(node, declarations) end)
      |> Enum.filter(fn
        {:ok, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:ok, {id, data}} -> {id, data} end)
      |> Map.new()

    node_errors =
      nodes_xml
      |> Enum.map(fn node -> build_node(node, declarations) end)
      |> Enum.filter(fn
        {:error, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:error, e} -> e end)

    {nodes, node_errors}
  end

  defp build_node(node, declarations) do
    id = Xml.element_attr(node, "id")
    type = Xml.node_type(node)
    name = Xml.element_attr(node, "name")

    if id == nil do
      {:error, Errors.error("unknown", "Node has no id attribute")}
    else
      base = %{"type" => type, "name" => name}

      # Parsed here rather than in each node clause, because what a node's expressions need
      # loaded is orthogonal to what kind of node it is -- a gateway, a user task and a
      # business rule task all read the subject the same way.
      with {:ok, load} <- build_load(id, node),
           {:ok, multi} <- build_multi_instance(id, node, type),
           {:ok, config} <- build_node_config(node, type, declarations) do
        {:ok,
         {id,
          base
          |> Map.merge(config)
          |> maybe_put_load(load)
          |> maybe_put("multi_instance", multi)}}
      end
    end
  end

  # A business rule task references a decision by name and declares, explicitly, what goes in
  # and what comes back out into routing. Both halves are deliberate.
  #
  # Inputs are declared rather than "the whole subject" so a decision cannot quietly start
  # depending on a field nobody meant to expose to it, and so the engine -- not the host --
  # evaluates the expressions.
  #
  # Outputs are *promoted* one named scalar at a time rather than merged wholesale, because a
  # token carries routing and not business data. The decision's full result goes to the host's
  # own record and to a process event; only the declared signals reach the token.
  defp build_node_config(node, "businessRuleTask", _declarations) do
    id = Xml.element_attr(node, "id")
    ext = Xml.find_extension_elements(node)

    case Xml.find_ash_elements(ext, "decision") do
      [] ->
        {:error,
         Errors.error(
           id,
           "businessRuleTask '#{id}' must have an ash:decision element with a non-empty ref attribute"
         )}

      [decision | _] ->
        build_business_rule_config(id, ext, decision)
    end
  end

  # A service or send task carries exactly one binding, and the compiler refuses both
  # or neither: the legacy `ash:taskConfig action=`, dispatched through the host's
  # ActionInvoker, or `ash:call`, a host Ash action invoked through the engine scope.
  # The action is the only required part of the legacy binding; the typed FEEL inputs
  # and promoted signals are optional on both and, when absent, are left off the node
  # entirely so documents written before they existed compile exactly as they always
  # did.
  defp build_node_config(node, type, _declarations)
       when type in ["serviceTask", "sendTask"] do
    id = Xml.element_attr(node, "id")
    ext = Xml.find_extension_elements(node)

    ash_task_configs = Xml.find_ash_elements(ext, "taskConfig")
    ash_calls = Xml.find_ash_elements(ext, "call")

    case {ash_calls, ash_task_configs} do
      {[], []} ->
        {:error,
         Errors.error(
           id,
           "#{type} '#{id}' must have an ash:taskConfig with a non-empty action attribute " <>
             "or an ash:call with a non-empty ref"
         )}

      {[_ | _], [_ | _]} ->
        {:error,
         Errors.error(
           id,
           "#{type} '#{id}' must not have both an ash:taskConfig and an ash:call; " <>
             "exactly one binding per service task"
         )}

      {[], [config | _]} ->
        action = Xml.element_attr(config, "action")

        cond do
          action == nil or String.trim(action) == "" ->
            {:error,
             Errors.error(
               id,
               "#{type} '#{id}' ash:taskConfig must have a non-empty action attribute"
             )}

          unknown_task_config_attr?(config, ["action"]) ->
            {k, _} = unknown_task_config_attr(config, ["action"])

            {:error,
             Errors.error(
               id,
               "Unknown ash: attribute '#{k}' on ash:taskConfig for #{type} '#{id}'"
             )}

          true ->
            with {:ok, inputs} <- build_inputs(type, id, ext),
                 {:ok, promote} <- build_promotions(type, id, ext),
                 {:ok, stub} <- build_stub(type, id, ext) do
              # Absent means absent: a service task written before typed inputs existed
              # must produce the same node it always produced.
              config_map =
                %{"action" => action}
                |> maybe_put("inputs", inputs)
                |> maybe_put("promote", promote)
                |> maybe_put("stub", stub)

              # Check for unknown ash child elements
              check_unknown_ash_children(
                config,
                node,
                ["candidates", "exclusions", "outcomes", "timers"],
                config_map
              )
            end
        end

      {[call | _], []} ->
        build_call_config(type, id, ext, call)
    end
  end

  defp build_node_config(node, "userTask", _declarations) do
    ext = Xml.find_extension_elements(node)
    ash_task_configs = Xml.find_ash_elements(ext, "taskConfig")

    case ash_task_configs do
      [] ->
        {:error,
         Errors.error(
           Xml.element_attr(node, "id"),
           "userTask '#{Xml.element_attr(node, "id")}' must have an ash:taskConfig"
         )}

      [config | _] ->
        # Check for unknown ash attributes
        known_attrs = MapSet.new([])
        ash_attrs = Xml.find_ash_attributes(config)
        unknown_ash = ash_attrs |> Enum.filter(fn {k, _} -> k not in known_attrs end)

        if unknown_ash != [] do
          {k, _} = hd(unknown_ash)

          {:error,
           Errors.error(
             Xml.element_attr(node, "id"),
             "Unknown ash: attribute '#{k}' on ash:taskConfig for userTask '#{Xml.element_attr(node, "id")}'"
           )}
        else
          build_user_task_config(config, node)
        end
    end
  end

  defp build_node_config(node, "endEvent", declarations) do
    id = Xml.element_attr(node, "id")
    ext = Xml.find_extension_elements(node)
    ash_task_configs = Xml.find_ash_elements(ext, "taskConfig")

    # Read straight off the XML rather than inferred later: the marker is what makes this end
    # event end the whole process instead of just this branch, and that difference has to be
    # visible in the compiled snapshot or the interpreter cannot act on it.
    terminate? =
      node
      |> Xml.get_element_children()
      |> Enum.any?(&(Xml.normalize_name(Xml.local_name(&1)) == "terminateEventDefinition"))

    error_definitions =
      node
      |> Xml.get_element_children()
      |> Enum.filter(&(Xml.normalize_name(Xml.local_name(&1)) == "errorEventDefinition"))

    with {:ok, error} <- build_error_end(id, error_definitions, declarations.errors),
         :ok <- check_end_markers(id, terminate?, error) do
      base =
        %{}
        |> then(&if(terminate?, do: Map.put(&1, "terminate", true), else: &1))
        |> then(&if(error, do: Map.put(&1, "error", error), else: &1))

      end_event_task_config(node, ash_task_configs, base)
    end
  end

  defp build_node_config(node, "boundaryEvent", declarations) do
    id = Xml.element_attr(node, "id")
    ref = Xml.element_attr(node, "attachedToRef")

    definitions =
      node
      |> Xml.get_element_children()
      |> Enum.filter(
        &(Xml.normalize_name(Xml.local_name(&1)) in [
            "timerEventDefinition",
            "errorEventDefinition"
          ])
      )

    with :ok <- check_attached_ref(id, ref),
         {:ok, interrupting?} <-
           check_cancel_activity(id, Xml.element_attr(node, "cancelActivity")),
         {:ok, definition} <- single_boundary_definition(id, definitions),
         {:ok, trigger} <- boundary_trigger(id, definition, interrupting?, declarations.errors) do
      {:ok,
       Map.merge(%{"attached_to" => String.trim(ref), "interrupting" => interrupting?}, trigger)}
    end
  end

  defp build_node_config(node, "intermediateCatchEvent", _declarations) do
    id = Xml.element_attr(node, "id")

    definitions =
      node
      |> Xml.get_element_children()
      |> Enum.filter(
        &(Xml.normalize_name(Xml.local_name(&1)) in [
            "timerEventDefinition",
            "messageEventDefinition",
            "signalEventDefinition",
            "conditionalEventDefinition"
          ])
      )

    case definitions do
      [] ->
        # A catch event with no definition is a catch with nothing to catch: the token would
        # park and never be woken by anything. Refused rather than compiled into a deadlock.
        {:error,
         Errors.error(
           id,
           "intermediateCatchEvent '#{id}' has no event definition; the token would wait " <>
             "for something that can never arrive. Supported: timerEventDefinition, " <>
             "messageEventDefinition, signalEventDefinition, conditionalEventDefinition"
         )}

      [_, _ | _] ->
        {:error,
         Errors.error(id, "intermediateCatchEvent '#{id}' has more than one event definition")}

      [definition] ->
        case Xml.normalize_name(Xml.local_name(definition)) do
          "timerEventDefinition" -> Timer.event_definition(id, definition, :catch)
          "messageEventDefinition" -> build_message_catch(id, node)
          "signalEventDefinition" -> build_signal_catch(id, definition)
          "conditionalEventDefinition" -> build_conditional_catch(id, node, definition)
        end
    end
  end

  defp build_node_config(node, "exclusiveGateway", _declarations) do
    default_flow = Xml.element_attr(node, "default")
    {:ok, Map.filter(%{"default_flow" => default_flow}, fn {_, v} -> v != nil end)}
  end

  # A throw waits for nothing: the token carries straight on through the outgoing flow while
  # the sweep delivers the signal to whoever was listening.
  # A call activity starts a child process and waits for it to finish -- process-as-action.
  #
  #     <bpmn2:callActivity id="Triage">
  #       <bpmn2:extensionElements>
  #         <ash:process key="clinic.triage"/>
  #       </bpmn2:extensionElements>
  #     </bpmn2:callActivity>
  #
  # `calledElement` is BPMN's own attribute for this and points at a process *id* in the same
  # definitions document. That is the wrong reference here: a child is a published definition
  # in its own right, resolved by key and version at start time like every other process, and
  # a document-local id could only ever name one drawn in the same file.
  #
  # Which version is the `ash:decision` vocabulary, for the same reason: `binding="latest"`
  # (the default) starts whatever is published under the key when the token arrives, and
  # `binding="pinned" version="2"` starts version 2 for as long as it stays published. Only a
  # pinned binding is written into the graph, so a diagram that says nothing compiles to the
  # snapshot it always did.
  defp build_node_config(node, "callActivity", _declarations) do
    id = Xml.element_attr(node, "id")
    ext = Xml.find_extension_elements(node)

    case Xml.find_ash_elements(ext, "process") do
      [] ->
        {:error,
         Errors.error(
           id,
           "callActivity '#{id}' has no ash:process naming the child to start"
         )}

      [_, _ | _] ->
        {:error, Errors.error(id, "callActivity '#{id}' has more than one ash:process")}

      [process] ->
        build_call_process(
          id,
          Xml.element_attr(process, "key"),
          Xml.element_attr(process, "binding") || "latest",
          Xml.element_attr(process, "version")
        )
    end
  end

  # A receive task is a message catch wearing an activity's shape. Same configuration, same
  # runtime, different rectangle -- which is the whole of what "sugar" should mean. If it
  # needed semantics of its own it would not have been earned.
  defp build_node_config(node, "receiveTask", _declarations) do
    build_message_catch(Xml.element_attr(node, "id"), node)
  end

  defp build_node_config(node, "intermediateThrowEvent", declarations) do
    build_signal_throw(Xml.element_attr(node, "id"), node, declarations.signals)
  end

  defp build_node_config(_node, type, _declarations)
       when type in ["startEvent", "parallelGateway"] do
    {:ok, %{}}
  end

  defp build_call_process(id, key, binding, version) do
    cond do
      blank?(key) ->
        {:error, Errors.error(id, "ash:process on '#{id}' has no key")}

      binding not in ["latest", "pinned"] ->
        {:error,
         Errors.error(
           id,
           ~s(callActivity '#{id}' ash:process binding must be "latest" or "pinned", got ) <>
             inspect(binding)
         )}

      # The same dangerous default the decision binding refuses: it reads as "this will not
      # move under me" and would behave as "latest".
      binding == "pinned" and blank?(version) ->
        {:error,
         Errors.error(
           id,
           ~s(callActivity '#{id}' ash:process binding="pinned" requires a version)
         )}

      # And its mirror: a diagram that names a version it does not run.
      binding == "latest" and not is_nil(version) ->
        {:error,
         Errors.error(
           id,
           ~s(callActivity '#{id}' ash:process names version #{inspect(version)} with ) <>
             ~s(binding="latest"; the version would be ignored. Use binding="pinned" to start it)
         )}

      binding == "pinned" ->
        case Integer.parse(String.trim(version)) do
          {n, ""} when n > 0 ->
            {:ok,
             %{
               "call_process" => %{
                 "key" => String.trim(key),
                 "binding" => "pinned",
                 "version" => n
               }
             }}

          _ ->
            {:error,
             Errors.error(
               id,
               "callActivity '#{id}' ash:process version must be a positive integer, got " <>
                 inspect(version)
             )}
        end

      true ->
        {:ok, %{"call_process" => %{"key" => String.trim(key)}}}
    end
  end

  # A conditional catch waits for the subject to become something. It parks, and every update
  # to that subject re-evaluates the condition against the record as it now is; the token
  # wakes the first time the answer is true.
  #
  #     <bpmn2:intermediateCatchEvent id="AwaitFunding">
  #       <bpmn2:conditionalEventDefinition>
  #         <bpmn2:condition xsi:type="bpmn2:tFormalExpression"
  #           language="feel">subject.balance >= 1000</bpmn2:condition>
  #       </bpmn2:conditionalEventDefinition>
  #       <bpmn2:extensionElements>
  #         <ash:subscribe resource="Account"/>
  #       </bpmn2:extensionElements>
  #     </bpmn2:intermediateCatchEvent>
  #
  # The resource must be declared even though the subject's type is known at run time, because
  # the correlator has to find these tokens *before* loading anything -- the signature is what
  # makes that a partial-index lookup rather than evaluating every parked condition against
  # every write in the system.
  #
  # Unlike a message catch there is no `match`: the correlation is the subject's own identity,
  # so the token's key is the subject id and the arriving event's `record_id` is what it is
  # compared against. Nothing for a modeller to get wrong, because there is nothing to write.
  defp build_conditional_catch(id, node, definition) do
    condition =
      definition
      |> Xml.get_element_children()
      |> Enum.find(&(Xml.normalize_name(Xml.local_name(&1)) == "condition"))

    ext = Xml.find_extension_elements(node)
    resource = Xml.find_ash_elements(ext, "subscribe") |> List.first()
    resource_name = resource && Xml.element_attr(resource, "resource")

    cond do
      is_nil(condition) ->
        {:error,
         Errors.error(
           id,
           "conditionalEventDefinition on '#{id}' has no condition; the token would park " <>
             "waiting for nothing to become true"
         )}

      blank?(resource_name) ->
        {:error,
         Errors.error(
           id,
           "conditional catch '#{id}' needs an ash:subscribe naming the resource whose " <>
             "updates it watches. Without one the correlator would have to evaluate every " <>
             "parked condition against every write in the system"
         )}

      true ->
        source = condition |> Xml.element_text() |> to_string() |> String.trim()

        case AshBpmn.Feel.compile(source) do
          {:ok, stored} ->
            {:ok,
             %{
               "catch" => %{
                 "kind" => "conditional",
                 "resource" => resource_name,
                 "condition" => stored
               }
             }}

          {:error, reason} ->
            {:error,
             Errors.error(id, "conditional catch '#{id}' has an invalid condition: #{reason}")}
        end
    end
  end

  # A signal throw broadcasts a name and waits for nothing: the token carries straight on
  # through the outgoing flow while the sweep delivers to whoever was listening.
  #
  # `signalRef` points at a `bpmn:signal` declared beside the process, exactly as `errorRef`
  # points at a `bpmn:error` -- which is why the error work had to come first, and why the
  # declaration table is now threaded into every node builder. The *name* is what travels, not
  # the id: a catch in another diagram has its own declaration with its own id, and only the
  # names can agree.
  defp build_signal_throw(id, node, declarations) do
    definitions =
      node
      |> Xml.get_element_children()
      |> Enum.filter(&(Xml.normalize_name(Xml.local_name(&1)) == "signalEventDefinition"))

    case definitions do
      [] ->
        {:error,
         Errors.error(
           id,
           "intermediateThrowEvent '#{id}' has no event definition; it would be a node that " <>
             "does nothing. Supported: signalEventDefinition"
         )}

      [_, _ | _] ->
        {:error,
         Errors.error(id, "intermediateThrowEvent '#{id}' has more than one event definition")}

      [definition] ->
        with {:ok, signal} <- resolve_signal(id, definition, declarations) do
          {:ok, %{"throw" => signal}}
        end
    end
  end

  # A catch listens by *ref*, resolved to a name the same way a throw is, so a diagram that
  # throws and catches its own signal agrees with itself and one that catches another's agrees
  # on the name alone.
  defp build_signal_catch(id, definition) do
    with {:ok, ref} <- signal_ref(id, definition) do
      {:ok, %{"catch" => %{"kind" => "signal", "ref" => ref}}}
    end
  end

  defp signal_ref(id, definition) do
    case Xml.element_attr(definition, "signalRef") do
      nil ->
        {:error,
         Errors.error(
           id,
           "signalEventDefinition on '#{id}' has no signalRef; a catch with no name would " <>
             "hear every signal, which is not listening"
         )}

      ref ->
        {:ok, ref}
    end
  end

  defp resolve_signal(id, definition, declarations) do
    with {:ok, ref} <- signal_ref(id, definition) do
      case Map.fetch(declarations, ref) do
        {:ok, %{"name" => name}} when is_binary(name) and name != "" ->
          {:ok, %{"ref" => ref, "name" => name}}

        {:ok, _} ->
          {:error,
           Errors.error(
             id,
             "signal '#{ref}' is declared with no name. The name is what travels between " <>
               "diagrams; the id is local to this one"
           )}

        :error ->
          {:error,
           Errors.error(
             id,
             "'#{id}' references signal '#{ref}', which is not declared. A bpmn:signal " <>
               "element with that id must sit beside the process, not inside it"
           )}
      end
    end
  end

  # A message catch waits for something that happens elsewhere in the application. The
  # `messageEventDefinition` says *that* it waits; the `ash:subscribe` element says what for,
  # because BPMN's own message plumbing (a `bpmn:message` declaration and a collaboration's
  # message flows) describes messages between pools and has nothing to say about an Ash
  # resource and action.
  #
  #   <bpmn2:intermediateCatchEvent id="AwaitPayment">
  #     <bpmn2:messageEventDefinition id="Msg_1"/>
  #     <bpmn2:extensionElements>
  #       <ash:subscribe resource="Payment" action="create"
  #                      correlate="subject.id" match="data.invoice_id"/>
  #     </bpmn2:extensionElements>
  #   </bpmn2:intermediateCatchEvent>
  #
  # Two expressions, evaluated at different times against different things, and the split is
  # the whole correlation model. `correlate` runs once at park against the subject, and the
  # answer is frozen onto the token -- so a subject edited during the wait cannot silently
  # change what the token is listening for. `match` runs at delivery against the arriving
  # event. A token is woken when the two answers are equal.
  defp build_message_catch(id, node) do
    ext = Xml.find_extension_elements(node)

    case Xml.find_ash_elements(ext, "subscribe") do
      [] ->
        {:error,
         Errors.error(
           id,
           "intermediateCatchEvent '#{id}' catches a message but declares no ash:subscribe, " <>
             "so nothing says which event it is waiting for"
         )}

      [_, _ | _] ->
        {:error,
         Errors.error(id, "intermediateCatchEvent '#{id}' has more than one ash:subscribe")}

      [subscribe] ->
        build_message_subscription(id, subscribe)
    end
  end

  defp build_message_subscription(id, subscribe) do
    resource = Xml.element_attr(subscribe, "resource")
    action = Xml.element_attr(subscribe, "action")
    correlate = Xml.element_attr(subscribe, "correlate")
    match = Xml.element_attr(subscribe, "match")
    lookback = Xml.element_attr(subscribe, "lookback")

    cond do
      blank?(resource) ->
        {:error, Errors.error(id, "ash:subscribe on '#{id}' has no resource")}

      blank?(correlate) or blank?(match) ->
        {:error,
         Errors.error(
           id,
           "ash:subscribe on '#{id}' needs both correlate and match. Without them every " <>
             "event of that kind would wake every token waiting for one, which is not " <>
             "correlation, it is a broadcast"
         )}

      true ->
        # Both parse at publish time, for the same reason flow conditions do: an expression
        # that cannot parse should be a compile error naming the node, not a token that parks
        # and is never woken because its key could not be computed at three in the morning.
        with {:ok, minutes} <- parse_lookback(id, lookback),
             {:ok, correlate_stored} <- AshBpmn.Feel.compile(correlate),
             {:ok, match_stored} <- AshBpmn.Feel.compile(match) do
          {:ok,
           %{
             "catch" => %{
               "kind" => "message",
               "resource" => resource,
               "action" => action,
               "correlate" => correlate_stored,
               "match" => match_stored,
               "lookback_minutes" => minutes
             }
           }}
        else
          # `parse_lookback/2` already builds a located error; the FEEL compiler returns a
          # bare reason that still needs one.
          {:error, %{} = located} ->
            {:error, located}

          {:error, reason} ->
            {:error,
             Errors.error(id, "ash:subscribe on '#{id}' has an invalid expression: #{reason}")}
        end
    end
  end

  # `lookback` buys back a race BPMN loses by design. A catch event receives what arrives
  # while it is listening, and an event that came first is missed -- right for a message meant
  # to be awaited, wrong for a reply that can legitimately beat the wait, because a process
  # that starts, does a little work and only then reaches its catch event can lose a response
  # that came back in between.
  #
  # Zero is the default and is BPMN-strict. Opting in is per node because it is a per-node
  # judgement: whether a reply can precede the wait is a property of that interaction, not of
  # the process.
  defp parse_lookback(_id, nil), do: {:ok, 0}

  defp parse_lookback(id, value) do
    case Integer.parse(String.trim(value)) do
      {minutes, ""} when minutes >= 0 ->
        {:ok, minutes}

      _ ->
        {:error,
         Errors.error(
           id,
           "ash:subscribe on '#{id}' has an invalid lookback '#{value}'; it is a whole " <>
             "number of minutes, and zero means BPMN-strict"
         )}
    end
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  # An error end event says the process ended badly *on purpose*, which is a thing no diagram
  # could say before: `mark_failed` is reachable only from retry exhaustion and means "the
  # engine gave up". That distinction is the entire payoff, and it is why the runtime gives it
  # its own instance status rather than reusing `:failed`.
  #
  # An error end event in a called child is also how the child hands its parent an error: the
  # parent's call activity catches it with an error boundary matching the code.
  defp build_error_end(_id, [], _declarations), do: {:ok, nil}

  defp build_error_end(id, [_, _ | _], _declarations),
    do: {:error, Errors.error(id, "endEvent '#{id}' has more than one errorEventDefinition")}

  defp build_error_end(id, [definition], declarations) do
    case Xml.element_attr(definition, "errorRef") do
      nil ->
        {:error,
         Errors.error(
           id,
           "endEvent '#{id}' throws an error with no errorRef. An anonymous error can be " <>
             "caught by anything, so nothing downstream could tell which error was thrown"
         )}

      ref ->
        resolve_error_ref(id, "endEvent", ref, declarations)
    end
  end

  defp resolve_error_ref(id, type, ref, declarations) do
    case Map.fetch(declarations, ref) do
      {:ok, declaration} ->
        {:ok, Map.put(declaration, "ref", ref)}

      :error ->
        {:error,
         Errors.error(
           id,
           "#{type} '#{id}' references error '#{ref}', which is not declared. A " <>
             "bpmn:error element with that id must sit beside the process, not inside it"
         )}
    end
  end

  # Both markers on one end event is well-formed XML and two different endings. The runtime
  # would take whichever it checked first and drop the other -- a marker drawn on the diagram
  # and silently ignored, which is the failure the whole refusal walk exists to prevent.
  defp check_end_markers(id, true, error) when not is_nil(error) do
    {:error,
     Errors.error(
       id,
       "endEvent '#{id}' carries both a terminateEventDefinition and an " <>
         "errorEventDefinition. They are two different endings and one would be ignored"
     )}
  end

  defp check_end_markers(_id, _terminate?, _error), do: :ok

  defp end_event_task_config(node, ash_task_configs, base) do
    case ash_task_configs do
      [] ->
        {:ok, base}

      [config | _] ->
        outcome = Xml.element_attr(config, "outcome")

        # Check for unknown ash attributes
        known_attrs = MapSet.new(["outcome"])
        ash_attrs = Xml.find_ash_attributes(config)

        unknown_ash =
          ash_attrs |> Enum.filter(fn {k, _} -> k not in known_attrs end)

        if unknown_ash != [] do
          {k, _} = hd(unknown_ash)

          {:error,
           Errors.error(
             Xml.element_attr(node, "id"),
             "Unknown ash: attribute '#{k}' on ash:taskConfig for endEvent '#{Xml.element_attr(node, "id")}'"
           )}
        else
          # Check for unknown child elements
          check_unknown_ash_children(
            config,
            node,
            ["candidates", "exclusions", "outcomes", "timers"]
          )
          |> case do
            {:ok, _} ->
              if outcome do
                {:ok, Map.put(base, "outcome", outcome)}
              else
                {:ok, base}
              end

            {:error, _} = err ->
              err
          end
        end
    end
  end

  # An intermediate catch event: the token stops here until something happens. Today the only
  # something is a timer.
  #
  # The delay is an ISO 8601 duration, read straight from `bpmn:timeDuration`, because that is
  # what BPMN specifies and what every modelling tool writes. Inventing `hours="4"` here would
  # mean a diagram drawn in Camunda or bpmn.io carries a delay this compiler cannot see -- the
  # single-artifact rule turned inside out.
  # A boundary event attaches to an activity rather than sitting on a sequence flow: when it
  # fires, the activity is interrupted and the branch leaves through the boundary's own flow.
  #
  # It is compiled as an ordinary entry in `nodes`, carrying `attached_to`, with a derived
  # `boundaries` index built beside `joins`. Keeping it out of `nodes` is the tempting shape
  # and breaks immediately: `build_flow/2` resolves every sequence flow's `sourceRef` against
  # `nodes`, so the boundary's own outgoing flow would fail with an error about the *flow*
  # referencing a non-existent source -- pointing the modeller away from the boundary.

  defp check_attached_ref(id, ref) when is_binary(ref) do
    if String.trim(ref) == "" do
      {:error, Errors.error(id, "boundaryEvent '#{id}' has an empty attachedToRef")}
    else
      :ok
    end
  end

  defp check_attached_ref(id, _ref) do
    {:error,
     Errors.error(
       id,
       "boundaryEvent '#{id}' has no attachedToRef; a boundary event with nothing to " <>
         "attach to is a decoration the diagram presents as control flow"
     )}
  end

  # `cancelActivity` defaults to true, which is the interrupting case and the only one
  # supported. Non-interrupting is refused by name rather than ignored: it spawns a second
  # branch while the activity keeps running, and the engine has no token topology for that --
  # no fork relating the two and no join that could reunite them.
  # `cancelActivity` defaults to true. Both settings are supported, and they are genuinely
  # different events rather than a flag on one: interrupting ends the activity and continues
  # from the boundary, non-interrupting leaves the activity running and starts a *second*
  # branch beside it.
  #
  # Non-interrupting was refused for a while, on the grounds that the engine had no token
  # topology for two concurrent branches. That turned out to be true of a narrower thing: an
  # instance completed on its first branch rather than its last, so any second branch was
  # unrunnable. With that fixed the topology is the ordinary fork's, and the refusal had
  # nothing left holding it up.
  defp check_cancel_activity(_id, value) when value in [nil, "true", "1"], do: {:ok, true}

  defp check_cancel_activity(_id, value) when value in ["false", "0"], do: {:ok, false}

  defp check_cancel_activity(id, value) do
    {:error,
     Errors.error(id, "boundaryEvent '#{id}' has a non-boolean cancelActivity '#{value}'")}
  end

  defp boundary_trigger(id, definition, interrupting?, errors) do
    case Xml.normalize_name(Xml.local_name(definition)) do
      "timerEventDefinition" ->
        Timer.event_definition(id, definition, {:boundary, interrupting?})

      "errorEventDefinition" ->
        build_error_catch(id, definition, interrupting?, errors)
    end
  end

  # An error boundary catches a business error the activity it sits on threw: a service or send
  # task's callee returning one, or a called child reaching an error end event. Camunda's model,
  # with three refusals.
  #
  # Non-interrupting is refused because BPMN has no such thing for errors: the activity that
  # threw has already stopped, so there is nothing left running for a second branch to run
  # beside.
  #
  # A catch with no errorRef is refused although Camunda reads it as catch-all. A catch-all is
  # the one boundary whose route depends on which errors a callee happens to throw rather than
  # on what the diagram says, and a callee that learns a new error would start taking it with
  # no change to the drawing. Naming the error keeps the diagram the whole of the routing.
  #
  # And an error with no errorCode is refused, because the code is what a thrown error is
  # matched on: a boundary for an error without one could never fire.
  defp build_error_catch(id, _definition, false, _errors) do
    {:error,
     Errors.error(
       id,
       ~s(boundaryEvent '#{id}' catches an error and sets cancelActivity="false". An error ) <>
         "boundary always interrupts: the activity that threw has already stopped, so " <>
         "there is nothing for a second branch to run beside"
     )}
  end

  defp build_error_catch(id, definition, true, errors) do
    case Xml.element_attr(definition, "errorRef") do
      nil ->
        {:error,
         Errors.error(
           id,
           "boundaryEvent '#{id}' catches an error with no errorRef. A catch-all would route " <>
             "by whichever errors the activity happens to throw; name the bpmn:error it is for"
         )}

      ref ->
        with {:ok, error} <- resolve_error_ref(id, "boundaryEvent", ref, errors) do
          if blank?(error["code"]) do
            {:error,
             Errors.error(
               id,
               "boundaryEvent '#{id}' catches error '#{ref}', which has no errorCode. A " <>
                 "thrown error is matched on its code, so this boundary could never fire"
             )}
          else
            {:ok, %{"error" => error}}
          end
        end
    end
  end

  defp single_boundary_definition(_id, [definition]), do: {:ok, definition}

  defp single_boundary_definition(id, []) do
    {:error,
     Errors.error(
       id,
       "boundaryEvent '#{id}' has no event definition; it would attach to the activity and " <>
         "never fire. Supported: timerEventDefinition, errorEventDefinition"
     )}
  end

  defp single_boundary_definition(id, _many) do
    {:error, Errors.error(id, "boundaryEvent '#{id}' has more than one event definition")}
  end

  # An `ash:call` names a callable the host declared in a domain's `callables` block —
  # the same reference spelling as `ash:decision`, `"Domain.name"`. Whether the ref
  # actually resolves, and whether the declared inputs name real arguments of the
  # callable, is the publish-time check in verify.ex; here the vocabulary is parsed and
  # its shape enforced. Inputs and promotions are the shared vocabulary of every node
  # kind that declares them (usage rule 12), so they are extracted by the same code and
  # land at the node level, exactly as on a businessRuleTask.
  defp build_call_config(type, id, ext, call) do
    ref = Xml.element_attr(call, "ref")

    cond do
      ref == nil or String.trim(ref) == "" ->
        {:error, Errors.error(id, "#{type} '#{id}' ash:call must have a non-empty ref attribute")}

      unknown_call_attr?(call) ->
        {k, _} = unknown_call_attr(call)

        {:error,
         Errors.error(id, "Unknown ash: attribute '#{k}' on ash:call for #{type} '#{id}'")}

      has_children?(call) ->
        name = call |> Xml.get_element_children() |> hd() |> Xml.local_name()

        {:error, Errors.error(id, "Unknown ash: element '#{name}' in ash:call for '#{id}'")}

      true ->
        with {:ok, inputs} <- build_inputs(type, id, ext),
             {:ok, promote} <- build_promotions(type, id, ext),
             {:ok, stub} <- build_stub(type, id, ext) do
          {:ok,
           %{"call" => %{"ref" => String.trim(ref)}}
           |> maybe_put("inputs", inputs)
           |> maybe_put("promote", promote)
           |> maybe_put("stub", stub)}
        end
    end
  end

  # `ref` is a plain attribute; anything else on the element — plain or
  # ash:-prefixed — is a typo, and moddle would drop it on the next save anyway.
  @known_call_attrs MapSet.new(["ref"])

  defp unknown_call_attr(call) do
    call
    |> Xml.element_attrs()
    |> Enum.find(fn {k, _} -> k not in @known_call_attrs end)
  end

  defp unknown_call_attr?(call), do: unknown_call_attr(call) != nil

  defp has_children?(call),
    do: Xml.get_element_children(call) != []

  defp build_business_rule_config(id, ext, decision) do
    ref = Xml.element_attr(decision, "ref")
    binding = Xml.element_attr(decision, "binding") || "latest"
    version = Xml.element_attr(decision, "version")
    # The name of the decision inside a multi-decision key. Optional; an empty
    # name is a typo, not a choice, so it is refused rather than trimmed away.
    name = Xml.element_attr(decision, "name")

    cond do
      ref == nil or String.trim(ref) == "" ->
        {:error,
         Errors.error(
           id,
           "businessRuleTask '#{id}' ash:decision must have a non-empty ref attribute"
         )}

      binding not in ["latest", "pinned"] ->
        {:error,
         Errors.error(
           id,
           "businessRuleTask '#{id}' ash:decision binding must be \"latest\" or \"pinned\", got #{inspect(binding)}"
         )}

      # A pinned binding without a version is the dangerous default: it reads as "this will not
      # move under me" and behaves as "latest".
      binding == "pinned" and (version == nil or String.trim(version) == "") ->
        {:error,
         Errors.error(
           id,
           "businessRuleTask '#{id}' ash:decision binding=\"pinned\" requires a version"
         )}

      name != nil and String.trim(name) == "" ->
        {:error,
         Errors.error(
           id,
           "businessRuleTask '#{id}' ash:decision name must be non-empty when present"
         )}

      true ->
        with {:ok, inputs} <- build_inputs("businessRuleTask", id, ext),
             {:ok, promote} <- build_promotions("businessRuleTask", id, ext) do
          decision_config =
            %{
              "ref" => String.trim(ref),
              "binding" => binding,
              "version" => version
            }
            |> maybe_put("name", name && String.trim(name))

          {:ok,
           %{
             "decision" => decision_config,
             "inputs" => inputs,
             "promote" => promote
           }}
        end
    end
  end

  # ── Shared inputs & promotions ───────────────────────────────────────────
  #
  # Declared inputs and promoted signals mean the same thing on every node kind that
  # carries them -- a decision call and an action call take their arguments from the same
  # context and promote onto the same token -- so both are extracted and validated here,
  # once, and every node's snapshot entries come out identical by construction.

  defp build_inputs(kind, node_id, ext) do
    ext
    |> Xml.find_ash_elements("inputs")
    |> Enum.flat_map(&Xml.find_ash_elements([&1], "input"))
    |> Enum.reduce_while({:ok, []}, fn input, {:ok, acc} ->
      name = Xml.element_attr(input, "name")
      from = Xml.element_attr(input, "from")

      cond do
        name == nil or String.trim(name) == "" ->
          {:halt, {:error, Errors.error(node_id, "#{kind} '#{node_id}' ash:input needs a name")}}

        from == nil or String.trim(from) == "" ->
          {:halt,
           {:error,
            Errors.error(
              node_id,
              "#{kind} '#{node_id}' ash:input '#{name}' needs a from expression"
            )}}

        true ->
          # The `from` expression is validated here, at publish time, for the same reason a
          # gateway condition is: a node that cannot build its inputs should fail
          # when someone publishes it, not when an instance reaches it.
          case AshBpmn.Feel.compile(from) do
            {:ok, stored} ->
              {:cont, {:ok, [%{"name" => String.trim(name), "from" => stored} | acc]}}

            {:error, message} ->
              {:halt,
               {:error,
                Errors.error(
                  node_id,
                  "#{kind} '#{node_id}' ash:input '#{name}' from expression is not valid FEEL: #{message}"
                )}}
          end
      end
    end)
    |> case do
      {:ok, inputs} -> {:ok, Enum.reverse(inputs)}
      error -> error
    end
  end

  # ── The stub a task answers from outside :live ──────────────────────────
  #
  # `<ash:stub>` stands in for a service or send task's callee when the instance is not
  # `:live` (`AshBpmn.ExecutionContext`): each `<ash:output name="..." from="FEEL"/>` is one
  # output, evaluated over the same context as the inputs and promoted under the same gate.
  # An empty stub answers with no outputs. No stub means the task is refused outside `:live`,
  # so the stub is the process's own statement that its task may be simulated, and how.
  # Absent means absent, so a diagram without one compiles to the node it always did.
  @known_stub_children MapSet.new(["output"])

  defp build_stub(kind, node_id, ext) do
    case Xml.find_ash_elements(ext, "stub") do
      [] ->
        {:ok, nil}

      [_, _ | _] ->
        {:error, Errors.error(node_id, "#{kind} '#{node_id}' has more than one ash:stub")}

      [stub] ->
        unknown_child =
          stub
          |> Xml.get_element_children()
          |> Enum.find(&(Xml.normalize_name(Xml.local_name(&1)) not in @known_stub_children))

        cond do
          Xml.element_attrs(stub) != [] ->
            {k, _} = hd(Xml.element_attrs(stub))

            {:error,
             Errors.error(node_id, "Unknown attribute '#{k}' on ash:stub for '#{node_id}'")}

          unknown_child ->
            {:error,
             Errors.error(
               node_id,
               "Unknown ash: element '#{Xml.local_name(unknown_child)}' in ash:stub for '#{node_id}'"
             )}

          true ->
            build_stub_outputs(kind, node_id, Xml.find_ash_elements([stub], "output"))
        end
    end
  end

  defp build_stub_outputs(kind, node_id, outputs) do
    outputs
    |> Enum.reduce_while({:ok, []}, fn output, {:ok, acc} ->
      name = output |> Xml.element_attr("name") |> trim_or_nil()
      from = output |> Xml.element_attr("from") |> trim_or_nil()

      cond do
        is_nil(name) ->
          {:halt, {:error, Errors.error(node_id, "#{kind} '#{node_id}' ash:output needs a name")}}

        Enum.any?(acc, &(&1["name"] == name)) ->
          {:halt,
           {:error,
            Errors.error(node_id, "#{kind} '#{node_id}' ash:stub declares '#{name}' twice")}}

        is_nil(from) ->
          {:halt,
           {:error,
            Errors.error(
              node_id,
              "#{kind} '#{node_id}' ash:output '#{name}' needs a from expression"
            )}}

        true ->
          case AshBpmn.Feel.compile(from) do
            {:ok, stored} ->
              {:cont, {:ok, [%{"name" => name, "from" => stored} | acc]}}

            {:error, message} ->
              {:halt,
               {:error,
                Errors.error(
                  node_id,
                  "#{kind} '#{node_id}' ash:output '#{name}' from expression is not valid FEEL: #{message}"
                )}}
          end
      end
    end)
    |> case do
      {:ok, outputs} -> {:ok, %{"outputs" => Enum.reverse(outputs)}}
      error -> error
    end
  end

  defp trim_or_nil(nil), do: nil

  defp trim_or_nil(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @max_promoted_signals 8

  defp build_promotions(kind, node_id, ext) do
    signals =
      ext
      |> Xml.find_ash_elements("promote")
      |> Enum.flat_map(&Xml.find_ash_elements([&1], "signal"))

    names = Enum.map(signals, &(Xml.element_attr(&1, "name") || ""))

    cond do
      Enum.any?(names, &(String.trim(&1) == "")) ->
        {:error, Errors.error(node_id, "#{kind} '#{node_id}' ash:signal needs a name")}

      length(Enum.uniq(names)) != length(names) ->
        {:error,
         Errors.error(
           node_id,
           "#{kind} '#{node_id}' promotes the same signal name twice"
         )}

      length(signals) > @max_promoted_signals ->
        {:error,
         Errors.error(
           node_id,
           "#{kind} '#{node_id}' promotes #{length(signals)} signals; at most " <>
             "#{@max_promoted_signals} are allowed -- a token carries routing, not business data"
         )}

      true ->
        {:ok,
         Enum.map(signals, fn signal ->
           name = signal |> Xml.element_attr("name") |> String.trim()

           %{
             "name" => name,
             # Which of the callee's outputs this signal takes. Defaults to the signal's own
             # name, which is the common case; `from` exists because the name a decision gives
             # an output and the name a process wants to route on are different vocabularies
             # owned by different people, and forcing them to coincide makes one of them
             # rename to suit the other. Either may be a dotted path
             # ("urgent.probability"), resolved one segment at a time into nested
             # outputs, through string and then atom keys at each level; the
             # runtime gate (`AshBpmn.Runtime.Promotion`) does the walking.
             "from" => (Xml.element_attr(signal, "from") || name) |> String.trim(),
             "required" => Xml.element_attr(signal, "required") in ["true", "1"]
           }
         end)}
    end
  end

  defp unknown_task_config_attr(config, known_attrs) do
    config
    |> Xml.find_ash_attributes()
    |> Enum.find(fn {k, _} -> k not in known_attrs end)
  end

  defp unknown_task_config_attr?(config, known_attrs) do
    unknown_task_config_attr(config, known_attrs) != nil
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp build_user_task_config(config, node) do
    id = Xml.element_attr(node, "id")

    # Check for unknown ash child elements
    known_children = MapSet.new(["candidates", "exclusions", "outcomes", "timers", "schedule"])

    children = Xml.get_element_children(config)

    unknown_children =
      Enum.filter(children, fn child ->
        name = Xml.normalize_name(Xml.local_name(child))
        name not in known_children
      end)

    if unknown_children != [] do
      name = Xml.local_name(hd(unknown_children))

      {:error,
       Errors.error(id, "Unknown ash: element '#{name}' in ash:taskConfig for userTask '#{id}'")}
    else
      # Parse candidates
      candidates =
        config
        |> Xml.find_children("candidates")
        |> Enum.flat_map(&Xml.get_element_children/1)
        |> Enum.map(fn cand ->
          %{
            "kind" => Xml.element_attr(cand, "kind"),
            "of" => Xml.element_attr(cand, "of")
          }
        end)
        |> Enum.filter(fn c -> c["kind"] != nil end)

      # Parse exclusions
      exclusions =
        config
        |> Xml.find_children("exclusions")
        |> Enum.flat_map(&Xml.get_element_children/1)
        |> Enum.map(fn excl ->
          %{"who" => Xml.element_attr(excl, "who")}
        end)
        |> Enum.filter(fn e -> e["who"] != nil end)

      # Parse outcomes
      outcomes =
        config
        |> Xml.find_children("outcomes")
        |> Enum.flat_map(&Xml.get_element_children/1)
        |> Enum.map(&Xml.element_attr(&1, "name"))
        |> Enum.filter(&(&1 != nil))

      # Parse timers. Every malformed one is a compile error naming the node; none is dropped.
      timers =
        config
        |> Xml.find_children("timers")
        |> Enum.flat_map(&Xml.get_element_children/1)
        |> Enum.with_index()
        |> Enum.map(fn {el, index} -> Timer.ash_timer(el, id, index) end)

      # Validate: >=1 candidate, >=1 outcome
      cond do
        error = Enum.find_value(timers, fn r -> match?({:error, _}, r) && elem(r, 1) end) ->
          {:error, error}

        candidates == [] ->
          {:error, Errors.error(id, "userTask '#{id}' must have at least one candidate")}

        outcomes == [] ->
          {:error, Errors.error(id, "userTask '#{id}' must have at least one outcome")}

        true ->
          with {:ok, schedule} <- build_schedule(config, id) do
            config_map =
              %{
                "candidates" => candidates,
                "exclusions" => exclusions,
                "outcomes" => outcomes,
                "timers" => Enum.map(timers, fn {:ok, timer} -> timer end),
                "schedule" => schedule
              }
              |> Map.filter(fn {_, v} -> v not in [[], nil] end)

            {:ok, config_map}
          end
      end
    end
  end

  # `<ash:schedule due="..." followUp="..."/>` (DESIGN.md §11.5): the task's due date and
  # follow-up date, each a duration from the task's creation or a FEEL expression returning a
  # date-time. Compiled here so a malformed one is an error naming the node; evaluated once, when
  # the task is created. Neither triggers anything by itself.
  @schedule_attrs %{"due" => "due", "followUp" => "follow_up"}

  defp build_schedule(config, id) do
    case Xml.find_children(config, "schedule") do
      [] ->
        {:ok, nil}

      [schedule] ->
        attrs = Xml.element_attrs(schedule)

        cond do
          unknown = Enum.find(attrs, fn {k, _} -> not Map.has_key?(@schedule_attrs, k) end) ->
            {k, _} = unknown

            {:error,
             Errors.error(
               id,
               "Unknown attribute '#{k}' on ash:schedule for userTask '#{id}'; " <>
                 "supported: due, followUp"
             )}

          Xml.get_element_children(schedule) != [] ->
            {:error,
             Errors.error(id, "ash:schedule for userTask '#{id}' must not have child elements")}

          attrs == [] ->
            {:error,
             Errors.error(
               id,
               "ash:schedule for userTask '#{id}' declares neither due nor followUp"
             )}

          true ->
            compile_schedule(attrs, id)
        end

      [_ | _] ->
        {:error, Errors.error(id, "userTask '#{id}' has more than one ash:schedule; write one")}
    end
  end

  defp compile_schedule(attrs, id) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn {attr, source}, {:ok, acc} ->
      case AshBpmn.Moment.compile(source) do
        {:ok, moment} ->
          {:cont, {:ok, Map.put(acc, Map.fetch!(@schedule_attrs, attr), moment)}}

        {:error, reason} ->
          {:halt,
           {:error, Errors.error(id, "ash:schedule #{attr} for userTask '#{id}' #{reason}")}}
      end
    end)
  end

  defp check_unknown_ash_children(config, node, known_children, extra \\ %{}) do
    id = Xml.element_attr(node, "id")
    known = MapSet.new(known_children)
    children = Xml.get_element_children(config)

    unknown =
      Enum.find(children, fn child ->
        name = Xml.normalize_name(Xml.local_name(child))
        name not in known
      end)

    if unknown do
      name = Xml.local_name(unknown)

      {:error, Errors.error(id, "Unknown ash: element '#{name}' in ash:taskConfig for '#{id}'")}
    else
      {:ok, extra}
    end
  end

  defp build_flows(flows_xml, nodes) do
    flows =
      flows_xml
      |> Enum.map(fn flow -> build_flow(flow, nodes) end)
      |> Enum.filter(fn
        {:ok, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:ok, {id, data}} -> {id, data} end)
      |> Map.new()

    flow_errors =
      flows_xml
      |> Enum.map(fn flow -> build_flow(flow, nodes) end)
      |> Enum.filter(fn
        {:error, _} -> true
        _ -> false
      end)
      |> Enum.map(fn {:error, e} -> e end)

    {flows, flow_errors}
  end

  defp build_flow(flow, nodes) do
    id = Xml.element_attr(flow, "id")
    source_ref = Xml.element_attr(flow, "sourceRef")
    target_ref = Xml.element_attr(flow, "targetRef")

    cond do
      id == nil ->
        {:error, Errors.error("unknown", "sequenceFlow has no id attribute")}

      source_ref == nil ->
        {:error, Errors.error(id, "sequenceFlow '#{id}' has no sourceRef")}

      target_ref == nil ->
        {:error, Errors.error(id, "sequenceFlow '#{id}' has no targetRef")}

      not Map.has_key?(nodes, source_ref) ->
        {:error,
         Errors.error(
           id,
           "sequenceFlow '#{id}' references non-existent source node '#{source_ref}'"
         )}

      not Map.has_key?(nodes, target_ref) ->
        {:error,
         Errors.error(
           id,
           "sequenceFlow '#{id}' references non-existent target node '#{target_ref}'"
         )}

      true ->
        # Parse condition expression
        condition =
          flow
          |> Xml.find_children("conditionExpression")
          |> List.first()
          |> case do
            nil ->
              nil

            expr_el ->
              # BPMN lets a formal expression declare its language. We accept FEEL and
              # nothing else -- and say so rather than ignoring the attribute, because a
              # document written against JUEL or Groovy would otherwise be published and
              # then quietly evaluated as FEEL, which is how a diagram and a system come to
              # mean different things.
              case Xml.element_attr(expr_el, "language") do
                lang when lang in [nil, "", "feel", "FEEL"] ->
                  :ok

                lang ->
                  throw(
                    {:flow_parse_error, id,
                     "conditionExpression language #{inspect(lang)} is not supported; " <>
                       "conditions are FEEL"}
                  )
              end

              body = Xml.element_text(expr_el)

              if body != nil and String.trim(body) != "" do
                case AshBpmn.Feel.compile(body) do
                  {:ok, stored} ->
                    stored

                  {:error, msg} ->
                    throw({:flow_parse_error, id, msg})
                end
              else
                nil
              end
          end

        {:ok,
         {id,
          %{
            "from" => source_ref,
            "to" => target_ref,
            "condition" => condition
          }}}
    end
  catch
    {:flow_parse_error, flow_id, msg} ->
      {:error, Errors.error(flow_id, "conditionExpression parse error: #{msg}")}
  end

  defp find_start(nodes) do
    nodes
    |> Enum.find(fn {_id, node} -> node["type"] == "startEvent" end)
    |> elem(0)
  end

  # Activity id -> the boundary events attached to it. Derived from `nodes` the way `joins`
  # is, so it cannot disagree with them. A list rather than a single id: one activity may
  # legitimately carry several boundaries.
  defp build_boundaries(nodes) do
    nodes
    |> Enum.filter(fn {_id, node} -> node["type"] == "boundaryEvent" end)
    |> Enum.group_by(fn {_id, node} -> node["attached_to"] end, fn {id, _node} -> id end)
  end

  defp build_joins(nodes, flows) do
    nodes
    |> Enum.filter(fn {id, node} ->
      node["type"] == "parallelGateway" and
        Enum.count(flows, fn {_fid, f} -> f["to"] == id end) > 1
    end)
    |> Enum.map(fn {id, _node} ->
      waits_for =
        flows
        |> Enum.filter(fn {_fid, f} -> f["to"] == id end)
        |> Enum.map(fn {_fid, f} -> f["from"] end)

      {id, %{"waits_for" => waits_for}}
    end)
    |> Map.new()
  end
end
