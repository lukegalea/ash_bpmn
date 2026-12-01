# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Web.DesignerLive do
  @moduledoc """
  BPMN process designer LiveView.

  Provides a `use` macro that injects a complete LiveView for editing a process
  definition. The host supplies a domain, process key, and optional actor resolver.

  ## Usage

      defmodule MyAppWeb.Bpmn.DesignerLive do
        use AshBpmn.Web.DesignerLive,
          domain: MyApp.Bpmn,
          process: "access_request",
          actor: {MyAppWeb.Bpmn.Helpers, :current_actor, []},
          actions: {MyAppWeb.Bpmn.Helpers, :action_catalogue, []},
          decisions: {MyAppWeb.Bpmn.Helpers, :decision_catalogue, []}
      end

      defmodule MyAppWeb.Bpmn.Helpers do
        # Feeds the service/send panel's action combobox: the Ash-constrained
        # ref a diagram binds becomes a suggestion, not a hand-typed string.
        def action_catalogue(_socket) do
          AshBpmn.Catalogue.AshActions.entries([
            {"appointment.check_in", MyApp.Clinical.Appointment, :check_in},
            {"appointment.check_out", MyApp.Clinical.Appointment, :check_out}
          ])
        end

        # Feeds the business-rule panel's decision combobox from your decision
        # catalogue (ash_decisions, or wherever your DMN keys live).
        def decision_catalogue(_socket), do: MyApp.Decisions.designer_catalogue()
      end

  ## Options

    * `:domain` — **required**. The host Ash domain with BPMN resources.
    * `:process` — the definition key to load or create. Optional: when it is omitted the
      key comes from the route (`:key` or `:process` in the path), which is what a
      multi-process application needs. Supplying neither is an error at mount, with a message
      saying so.
    * `:actor` — optional `{module, function, args}` tuple; called with
      `module.function(args ++ [socket])` to resolve the current actor. Without
      it the actor is the socket's `:current_user` assign. Either way it is the
      actor every write is authorized for; see "Every write is authorized".
    * `:decisions` — optional `{module, function, args}` tuple; called with
      `module.function(args ++ [socket])` on mount and on every `handle_params`,
      and expected to return the decision catalogue: a list of entries shaped
      `%{key: key, name: name, status: :draft | :published,
      latest_published_version: pos_integer | nil, has_draft: boolean,
      decisions: [%{name: name, inputs: [...], outputs: [...]}]}`. A failure is
      swallowed and the panel falls back to free text.
    * `:actions` — optional `{module, function, args}` tuple; same convention,
      returning the action catalogue: a list of
      `%{ref: ref, label: label, description: description | nil,
      args: [%{name: name, type: type, allow_nil?: boolean,
      description: description | nil}]}`. One row per declared argument is
      rendered for the selected action. `AshBpmn.Catalogue.AshActions` builds
      these straight from `{ref, resource, action}` triples.
    * `:decision_editor` — optional `{module, function, args}` tuple; called
      with `module.function(args ++ [decision_key, socket])` and expected to
      answer with an href (or nil) for editing that decision, which becomes the
      business rule panel's "Edit decision ↗" link.
    * `:baseline` — optional `{module, function, args}` tuple; called with
      `module.function(args ++ [process_key, socket])` when the scope has neither
      a draft nor a published definition of its own for the key. Answer `nil`, or
      a map (or definition struct) with `:xml` and optionally `:version` and
      `:name`: the definition this scope would run if it changed nothing — a
      centrally shipped baseline, say. The designer shows it **read-only**.
    * `:customize` — optional `{module, function, args}` tuple; called with
      `module.function(args ++ [process_key, socket])` when someone presses
      Customize on a read-only baseline. Expected to create the scope's own draft
      (a copy of the baseline, with whatever lineage the host records) and
      answer `{:ok, draft}` or `{:error, message}`. Without it a baseline is
      view-only.

  ## Opening the designer writes nothing

  Looking is not editing. Opening the designer on a key reads what exists and
  shows it; the draft row is created by the **first save**, from the XML being
  saved. What is shown before then, in order:

    1. the scope's draft for the key, if it has one;
    2. otherwise its latest published definition — saving starts a draft from
       what is live, never from a blank canvas floating over a real process;
    3. otherwise the `:baseline`, read-only, with a Customize button when
       `:customize` is configured — a baseline belongs to somebody else, and
       copying it is a decision with lineage the host may need to record, so it
       is never a side effect of a save;
    4. otherwise `template_xml/1`, a start → task → end starter with a diagram.

  ## The catalogue-backed fields are comboboxes

  When a catalogue is configured, its panel field — the service/send action
  ref, the business-rule decision ref — renders as a **combobox**: a text input
  over a native `<datalist>` of the entries, rather than a select. It is
  searchable and keyboard-navigable, and still writable with a ref that does
  not exist yet, because authoring runs ahead of the actions and decisions it
  binds. The trade-off is deliberate: a value matching no entry is only
  *warned* about (the field's error styling plus a note), never blocked — Apply
  carries it, and publish-time verification is the gate. The options travel
  with the panel markup, static for the catalogue's life: nothing is fetched
  per keystroke. With no catalogue option the field stays the plain free-text
  input it always was.

  The service/send panel additionally offers the `ash:call` binding beside the
  legacy action: a dropdown of the callables the *configured* domains expose
  (`callables do ... end`, see `AshBpmn.Domain`), with one FEEL row per the
  callable's declared action argument. No option configures it — the list is
  read from `AshBpmn.Runtime.DomainResolver.domains/0` at mount and on every
  `handle_params`, the same cadence the catalogues use. Exactly one binding per
  task is the compiler's rule; picking one in the panel clears the other.

  ## Every write is authorized

  Mounting the designer is the host's gate (its router, `live_session` and
  `on_mount`). Each event that writes is gated again, because a LiveView event is
  a request of its own: before a save, a publish, a discard or a Customize, the
  designer asks `Ash.can?/3` whether the actor may run that action of the host's
  definition resource:

    * the first save and Customize — `:create` on the resource;
    * a save onto a draft — `:save_xml` on the draft;
    * Publish — `:publish` on the draft;
    * Discard — `:discard` on the draft.

  The question is asked as the actor alone, without the engine's context mark,
  so the host's own policies on its definition resource answer it; the engine
  bypass the resource macro emits does not. A host grants authoring by writing
  policies that authorize those actions for the people who may author.

  It fails closed. With no actor, or an answer that is not a plain yes, the event
  writes nothing and the flash says why.

  ## Testability

  Save and Publish are backed by hidden `<form>` elements so tests can use
  `element |> render_submit(%{...})` without needing the JS hook. The same
  handlers also handle hook-pushed events for the real browser flow.

  ## Events

  Client → Server (from JS hook via `pushEvent`):
    * `save_xml` — xml saved from the modeler
    * `selection_changed` — node selected/deselected in the canvas
    * `dirty_changed` — canvas modified flag

  Server → Client (via `push_event` to JS hook):
    * `load_xml` — replace canvas XML. Carries `route_key` when sent on entering
      the route, which includes every reconnect; the hook keeps a canvas that
      already holds the document or has unsaved edits to the same key
    * `collect_xml` — request XML from the modeler
    * `apply_config` — update node extension elements, a sequence flow's
      condition expression, or an exclusive gateway's default flow
    * `highlight` — mark the elements named by compile errors on the canvas
    * `select_element` — select an element and bring it into view
    * `fit` — zoom to fit

  Form-driven (testable without JS):
    * `save_xml_form` — hidden form submit carrying XML
    * `publish_form` — hidden form submit that saves then publishes

  Discard (`discard`, the "Discard draft" button) deletes the stored draft through the
  definition's `:discard` action and falls back to what the key shows without one.
  """

  # `use`, not `import`: the properties panel declares attrs on its function
  # components, which the declarative API only allows in a using module.
  use Phoenix.Component

  defmacro __using__(opts) do
    domain = Keyword.fetch!(opts, :domain)
    # Optional since the designer learned to take its key from the route. A multi-process
    # application -- and any application whose tenants author their own processes -- cannot
    # declare one LiveView module per process key, which is what a compile-time-only option
    # forces.
    process_key = Keyword.get(opts, :process)
    actor_mfa = Keyword.get(opts, :actor, nil)
    # The catalogues. Each is an optional {module, function, args} tuple called with
    # `module.function(args ++ [socket])`; the panel renders comboboxes from what
    # comes back and falls back to free text when the option is absent or the
    # call fails.
    decisions_mfa = Keyword.get(opts, :decisions, nil)
    actions_mfa = Keyword.get(opts, :actions, nil)
    decision_editor_mfa = Keyword.get(opts, :decision_editor, nil)
    baseline_mfa = Keyword.get(opts, :baseline, nil)
    customize_mfa = Keyword.get(opts, :customize, nil)

    # A literal compile-time key can never be missing, so the "no process key" error is only
    # generated when the key is not a literal. The type checker flags that raise as dead code
    # otherwise.
    resolve_key_fun =
      if is_binary(process_key) do
        quote do
          defp ash_bpmn_resolve_key(params) do
            params["key"] || params["process"] || @ash_bpmn_designer_process_key
          end
        end
      else
        quote do
          defp ash_bpmn_resolve_key(params) do
            params["key"] || params["process"] || @ash_bpmn_designer_process_key ||
              raise """
              ash_bpmn: the designer has no process key.

              Either pass one at compile time:

                  use AshBpmn.Web.DesignerLive, domain: MyApp.Bpmn, process: "access_request"

              or put it in the route, which is what a multi-process application wants:

                  live "/processes/:key/designer", MyAppWeb.Bpmn.DesignerLive
              """
          end
        end
      end

    quote do
      use Phoenix.LiveView

      import Phoenix.LiveView.Helpers
      import Phoenix.HTML

      require Ash.Query

      @ash_bpmn_designer_domain unquote(domain)
      @ash_bpmn_designer_process_key unquote(process_key)
      # NOT `Macro.escape/1`. The option arrives as AST -- `{{:__aliases__, _, [...]}, :fun,
      # []}` -- and escaping it stores the AST *of that AST*, so the module reaches
      # `apply/3` as an unexpanded alias tuple rather than an atom (`ArgumentError: 2nd
      # argument: not an atom`, with nothing pointing at the option). Unquoting injects the
      # AST where it is evaluated, which resolves the alias against the using module.
      @ash_bpmn_designer_actor_mfa unquote(actor_mfa)
      @ash_bpmn_designer_decisions_mfa unquote(decisions_mfa)
      @ash_bpmn_designer_actions_mfa unquote(actions_mfa)
      @ash_bpmn_designer_decision_editor_mfa unquote(decision_editor_mfa)
      @ash_bpmn_designer_baseline_mfa unquote(baseline_mfa)
      @ash_bpmn_designer_customize_mfa unquote(customize_mfa)

      # The route wins over the compile-time option, so one module can serve every process a
      # tenant authors. Neither being present is a configuration error rather than a blank
      # page: the designer has nothing to open.
      unquote(resolve_key_fun)

      # ── Mount & handle_params ────────────────────────────────────────────

      @impl true
      def mount(_params, _session, socket) do
        {:ok,
         socket
         |> assign(
           definition_key: @ash_bpmn_designer_process_key,
           definition: nil,
           xml: "",
           latest_published: nil,
           # Where the canvas came from: :draft, :published, :baseline or :template.
           # Only a draft is a row; everything else is shown, not stored.
           origin: nil,
           baseline: nil,
           read_only: false,
           can_customize: @ash_bpmn_designer_customize_mfa != nil,
           selected: nil,
           dirty: false,
           errors: [],
           graph: nil,
           pending_publish: false,
           # Inline FEEL verdicts for the panel: %{field => :ok | {:error, msg}}.
           feel: %{}
         )
         |> ash_bpmn_load_catalogues()}
      end

      @impl true
      def handle_params(params, _uri, socket) do
        socket = assign(socket, :definition_key, ash_bpmn_resolve_key(params))
        socket = load_definition(socket)
        # The catalogues can depend on the tenant, which the route may just have changed.
        socket = ash_bpmn_load_catalogues(socket)

        if connected?(socket) do
          socket =
            push_event(socket, "load_xml", %{
              xml: socket.assigns.xml,
              route_key: socket.assigns.definition_key
            })

          # A definition that arrives with errors highlights its broken elements
          # right away; the hook replays the payload once the import resolves.
          socket =
            if socket.assigns.errors != [] do
              push_event(socket, "highlight", %{
                node_ids: AshBpmn.Web.DesignerLive.error_element_ids(socket.assigns.errors)
              })
            else
              socket
            end

          {:noreply, socket}
        else
          {:noreply, socket}
        end
      end

      # ── Hook events ────────────────────────────────────────────────────

      @impl true
      def handle_event("save_xml", %{"xml" => xml}, socket) do
        socket = do_save_xml(socket, xml)

        socket =
          if socket.assigns[:pending_publish] do
            do_publish(socket)
          else
            socket
          end

        {:noreply, socket}
      end

      @impl true
      def handle_event("selection_changed", params, socket) do
        selected =
          case params do
            %{"id" => id, "type" => type, "name" => name} ->
              # `config` is the element's *current* ash: binding, read from the
              # modeller rather than from the last-saved XML — the panel has to
              # render what is on the canvas now, or Apply would overwrite it
              # with the blanks the user was shown.
              %{
                id: id,
                type: type,
                name: name,
                config: AshBpmn.Web.DesignerLive.normalize_config(params["config"])
              }

            _ ->
              nil
          end

        {:noreply,
         socket
         |> assign(:selected, selected)
         # A new selection means new expressions; last selection's verdicts
         # would point at fields this panel may not even render.
         |> assign(:feel, %{})}
      end

      @impl true
      def handle_event("dirty_changed", %{"dirty" => dirty}, socket) do
        {:noreply, assign(socket, :dirty, dirty)}
      end

      @impl true
      def handle_event("import_error", %{"message" => message}, socket) do
        errors = [%{"path" => "xml", "message" => message} | socket.assigns.errors]
        {:noreply, assign(socket, :errors, errors)}
      end

      # ── Button events ───────────────────────────────────────────────────

      @impl true
      def handle_event("collect-xml", _params, socket) do
        {:noreply, push_event(socket, "collect_xml", %{})}
      end

      @impl true
      def handle_event("publish", _params, socket) do
        {:noreply,
         socket
         |> assign(:pending_publish, true)
         |> push_event("collect_xml", %{})}
      end

      @impl true
      def handle_event("revert", _params, socket) do
        socket = load_definition(socket)

        {:noreply,
         socket
         |> assign(:dirty, false)
         |> push_event("load_xml", %{xml: socket.assigns.xml})}
      end

      # Copying a baseline is the host's act, not ours: it knows where baselines live and
      # what lineage to record. The designer only asks, then reloads onto the draft that now
      # exists.
      #
      # Customizing creates the scope's own draft, so it asks the same question as a first save:
      # may this actor create a definition here.
      @impl true
      def handle_event("customize", _params, socket) do
        {:ok, %{definition: definition_mod}} =
          AshBpmn.Resources.for_domain(@ash_bpmn_designer_domain)

        case AshBpmn.Web.DesignerLive.authorize(definition_mod, :create, ash_bpmn_scope(socket)) do
          :ok ->
            {:noreply,
             AshBpmn.Web.DesignerLive.customize(
               @ash_bpmn_designer_customize_mfa,
               socket.assigns.definition_key,
               socket,
               &ash_bpmn_customized/1
             )}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}
        end
      end

      defp ash_bpmn_customized(socket) do
        socket = load_definition(socket)

        socket
        |> assign(:dirty, false)
        |> put_flash(:info, "Draft created from the baseline. Publish it to switch over.")
        |> push_event("load_xml", %{xml: socket.assigns.xml})
      end

      @impl true
      def handle_event("discard", _params, socket) do
        {:noreply, ash_bpmn_discard(socket)}
      end

      @impl true
      def handle_event("fit", _params, socket) do
        {:noreply, push_event(socket, "fit", %{})}
      end

      # ── Hidden form handlers (testable without JS) ────────────────────

      @impl true
      def handle_event("save_xml_form", %{"xml" => xml}, socket) do
        {:noreply, do_save_xml(socket, xml)}
      end

      @impl true
      def handle_event("publish_form", %{"xml" => xml}, socket) do
        socket = do_save_xml(socket, xml)

        {:noreply, do_publish(socket)}
      end

      # ── Config update ───────────────────────────────────────────────────

      @impl true
      def handle_event("update-config", params, socket) do
        id = params["element_id"] || params["id"] || ""
        name = params["name"] || ""

        config =
          build_config_from_params(
            params,
            socket.assigns[:actions] || [],
            socket.assigns[:callables] || []
          )

        config =
          AshBpmn.Web.DesignerLive.carry_unedited(config, params, socket.assigns[:selected])

        payload = %{id: id, name: name, config: config}

        # A gateway condition and a gateway's default flow are not ash: config:
        # they live on the flow's conditionExpression child and the gateway's
        # default attribute. They travel beside the config so the hook can put
        # each part of the payload where the compiler reads it from.
        payload =
          case params["type"] do
            "bpmn:SequenceFlow" ->
              Map.put(payload, :condition, params["condition"] || "")

            "bpmn:ExclusiveGateway" ->
              Map.put(payload, :default_flow, params["default_flow"] || "")

            _ ->
              payload
          end

        {:noreply, push_event(socket, "apply_config", payload)}
      end

      # A select inside the properties panel changed before Apply — most usefully the
      # action select on a service task, whose declared argument rows only exist once
      # the action is chosen. Re-render the panel around the new selection.
      @impl true
      def handle_event("panel-changed", params, socket) do
        handle_panel_change(params, socket)
      end

      # Any FEEL-bearing field changed: validate it through the one FEEL seam
      # the package has and show the verdict next to the field, before Apply
      # is pressed and long before publish.
      @impl true
      def handle_event("validate-feel", params, socket) do
        handle_panel_change(params, socket)
      end

      # An error row was clicked: bring the offending element into view and
      # open its panel, through the same selection channel a canvas click uses.
      @impl true
      def handle_event("focus-error", %{"path" => path}, socket) do
        {:noreply, push_event(socket, "select_element", %{id: path})}
      end

      defp handle_panel_change(params, socket) do
        case socket.assigns[:selected] do
          nil ->
            {:noreply, socket}

          selected ->
            config =
              AshBpmn.Web.DesignerLive.merge_panel_config(
                params,
                selected.config,
                socket.assigns[:actions] || [],
                socket.assigns[:callables] || []
              )

            selected = %{
              selected
              | name: if(Map.has_key?(params, "name"), do: params["name"], else: selected.name),
                config: config
            }

            {:noreply,
             socket
             |> assign(:selected, selected)
             |> assign(:feel, AshBpmn.Web.DesignerLive.validate_feel(selected))}
        end
      end

      # ── Render delegates to the component module ─────────────────────────

      @impl true
      def render(assigns) do
        AshBpmn.Web.DesignerLive.__render__(assigns)
      end

      # ── Private helpers ─────────────────────────────────────────────────

      # Refresh the catalogue assigns. Called from mount and handle_params: the
      # catalogues may be tenant-scoped, and the tenant can change between params.
      # The callable list rides along on the same cadence — its domains are app
      # config, but the refresh cost is one introspection pass and keeping the
      # two in step means the panel never shows a callable a fresh catalogue
      # disagrees with.
      defp ash_bpmn_load_catalogues(socket) do
        socket
        |> assign(
          :decisions,
          AshBpmn.Web.DesignerLive.catalogue(@ash_bpmn_designer_decisions_mfa, socket)
        )
        |> assign(
          :actions,
          AshBpmn.Web.DesignerLive.catalogue(@ash_bpmn_designer_actions_mfa, socket)
        )
        |> assign(:callables, AshBpmn.Web.DesignerLive.callable_entries())
        |> assign(:decision_editor_href, ash_bpmn_editor_href_fn(socket))
      end

      # The editor link is resolved per decision key at render time, against the socket
      # this navigation came in on. The case lives in the shared module — see the note
      # on `catalogue/2` for why it must not be inlined here.
      defp ash_bpmn_editor_href_fn(socket) do
        fn key ->
          AshBpmn.Web.DesignerLive.editor_href(
            @ash_bpmn_designer_decision_editor_mfa,
            key,
            socket
          )
        end
      end

      # Who is acting, in which tenant. See `AshBpmn.Web.DesignerLive.scope/2`.
      defp ash_bpmn_scope(socket) do
        AshBpmn.Web.DesignerLive.scope(@ash_bpmn_designer_actor_mfa, socket)
      end

      # Reads what exists for the key and shows it. Writes nothing: see "Opening the
      # designer writes nothing" in the moduledoc.
      defp load_definition(socket) do
        {:ok, %{definition: definition_mod}} =
          AshBpmn.Resources.for_domain(@ash_bpmn_designer_domain)

        key = socket.assigns.definition_key
        opts = AshBpmn.Scope.engine(ash_bpmn_scope(socket))

        latest_published =
          case definition_mod.latest_published(key, opts) do
            {:ok, [pub | _]} -> pub
            [pub | _] -> pub
            _ -> nil
          end

        # A draft is edited in place until published; find it by key+status.
        # `do_filter/2` (not the filter macro) because the resource module is
        # only known at runtime — the macro resolves bare fields statically.
        draft =
          definition_mod
          |> Ash.Query.for_read(:read, %{}, opts)
          |> Ash.Query.do_filter(key: key, status: :draft)
          |> Ash.read_one!(opts)

        socket =
          socket
          |> assign(:definition, draft)
          |> assign(:latest_published, latest_published)
          |> assign(:baseline, nil)
          |> assign(:read_only, false)

        cond do
          draft ->
            ash_bpmn_show(socket, :draft, draft.xml, draft.errors, draft.graph)

          latest_published ->
            ash_bpmn_show(
              socket,
              :published,
              latest_published.xml,
              latest_published.errors,
              latest_published.graph
            )

          true ->
            view =
              AshBpmn.Web.DesignerLive.unstored_view(@ash_bpmn_designer_baseline_mfa, key, socket)

            socket
            |> assign(:baseline, view.baseline)
            |> assign(:read_only, view.read_only)
            |> ash_bpmn_show(view.origin, view.xml, [], nil)
        end
      end

      defp ash_bpmn_show(socket, origin, xml, errors, graph) do
        socket
        |> assign(:origin, origin)
        |> assign(:xml, xml)
        |> assign(:errors, AshBpmn.Web.DesignerLive.normalize_errors(errors))
        |> assign(:graph, graph)
      end

      # A baseline is somebody else's definition. Saving over it would either fail (it is
      # not in this scope) or, worse, quietly start a copy with no lineage -- so the only
      # way from here to an editable draft is Customize.
      defp do_save_xml(%{assigns: %{read_only: true}} = socket, _xml) do
        put_flash(
          socket,
          :error,
          "This is a baseline and is read-only. Customize it to edit a copy of your own."
        )
      end

      defp do_save_xml(socket, xml) do
        {:ok, %{definition: definition_mod}} =
          AshBpmn.Resources.for_domain(@ash_bpmn_designer_domain)

        scope = ash_bpmn_scope(socket)
        opts = AshBpmn.Scope.engine(scope)

        result =
          case socket.assigns.definition do
            # The first save is what creates the draft -- from the XML being saved, so the
            # row never holds anything nobody chose to keep.
            nil ->
              with :ok <- AshBpmn.Web.DesignerLive.authorize(definition_mod, :create, scope) do
                draft =
                  AshBpmn.Web.DesignerDraft.create_or_reread!(
                    definition_mod,
                    socket.assigns.definition_key,
                    xml,
                    opts
                  )

                # Lost a race to someone else's first save: theirs is the draft now, and this
                # save lands on it the way any later save would. (Compared trimmed: the
                # string type trims what it stores.)
                if draft.xml == String.trim(xml),
                  do: {:ok, draft},
                  else: ash_bpmn_save_over(definition_mod, draft, xml, scope, opts)
              end

            definition ->
              ash_bpmn_save_over(definition_mod, definition, xml, scope, opts)
          end

        case result do
          # Refused before anything was written. A publish waiting on this save waits on
          # nothing now.
          {:error, message} when is_binary(message) ->
            socket
            |> assign(:dirty, true)
            |> assign(:pending_publish, false)
            |> put_flash(:error, message)

          {:ok, updated} ->
            socket
            |> assign(:definition, updated)
            |> assign(:origin, :draft)
            |> assign(:xml, updated.xml)
            |> assign(:errors, AshBpmn.Web.DesignerLive.normalize_errors(updated.errors))
            |> assign(:graph, updated.graph)
            |> assign(:dirty, false)
            |> put_flash(:info, "Saved")
            # An empty list clears whatever was highlighted: the errors surface
            # and the canvas markers must agree about what is broken.
            |> push_event("highlight", %{
              node_ids: AshBpmn.Web.DesignerLive.error_element_ids(updated.errors)
            })

          {:error, error} ->
            socket
            |> assign(:dirty, true)
            |> put_flash(:error, Exception.message(error))
        end
      end

      defp ash_bpmn_save_over(definition_mod, definition, xml, scope, opts) do
        with :ok <- AshBpmn.Web.DesignerLive.authorize(definition, :save_xml, scope) do
          definition_mod.save_xml(definition, xml, opts)
        end
      end

      # Abandons the draft and falls back to whatever the key shows without one: the scope's
      # published definition, the baseline, or the template. Same authority as a save -- the
      # same actor, through the same scope -- and the action itself refuses anything that is
      # not a draft.
      defp ash_bpmn_discard(%{assigns: %{definition: %{status: :draft} = draft}} = socket) do
        {:ok, %{definition: definition_mod}} =
          AshBpmn.Resources.for_domain(@ash_bpmn_designer_domain)

        scope = ash_bpmn_scope(socket)

        case AshBpmn.Web.DesignerLive.authorize(draft, :discard, scope) do
          :ok -> ash_bpmn_run_discard(socket, definition_mod, draft, AshBpmn.Scope.engine(scope))
          {:error, message} -> put_flash(socket, :error, message)
        end
      end

      defp ash_bpmn_run_discard(socket, definition_mod, draft, opts) do
        case definition_mod.discard(draft, opts) do
          {:error, error} ->
            put_flash(socket, :error, Exception.message(error))

          _discarded ->
            socket = load_definition(socket)

            socket
            |> assign(:dirty, false)
            |> assign(:selected, nil)
            |> put_flash(:info, "Draft discarded.")
            |> push_event("load_xml", %{xml: socket.assigns.xml})
            |> push_event("highlight", %{node_ids: []})
        end
      end

      defp ash_bpmn_discard(socket),
        do: put_flash(socket, :error, "There is no draft to discard.")

      # Nothing to publish: a read-only baseline, or a save that did not produce a draft
      # (its flash already says why).
      defp do_publish(%{assigns: %{read_only: true}} = socket),
        do: assign(socket, :pending_publish, false)

      defp do_publish(%{assigns: %{definition: nil}} = socket),
        do: assign(socket, :pending_publish, false)

      defp do_publish(socket) do
        {:ok, %{definition: definition_mod}} =
          AshBpmn.Resources.for_domain(@ash_bpmn_designer_domain)

        definition = socket.assigns.definition
        scope = ash_bpmn_scope(socket)

        case AshBpmn.Web.DesignerLive.authorize(definition, :publish, scope) do
          :ok ->
            ash_bpmn_run_publish(socket, definition_mod, definition, AshBpmn.Scope.engine(scope))

          {:error, message} ->
            socket
            |> assign(:pending_publish, false)
            |> put_flash(:error, message)
        end
      end

      defp ash_bpmn_run_publish(socket, definition_mod, definition, opts) do
        case definition_mod.publish(definition, opts) do
          {:ok, published} ->
            socket
            |> assign(:definition, published)
            |> assign(:errors, [])
            |> assign(:pending_publish, false)
            |> put_flash(:info, "Published v#{published.version}")
            |> push_event("highlight", %{node_ids: []})

          {:error, error} ->
            socket
            |> assign(:pending_publish, false)
            |> put_flash(:error, Exception.message(error))
            |> push_event("highlight", %{
              node_ids: AshBpmn.Web.DesignerLive.error_element_ids(socket.assigns.errors)
            })
        end
      end

      defp build_config_from_params(params, actions, callables) do
        type = params["type"] || ""

        case type do
          "bpmn:ServiceTask" ->
            service_task_config(params, actions, callables)

          "bpmn:SendTask" ->
            service_task_config(params, actions, callables)

          "bpmn:BusinessRuleTask" ->
            version =
              if params["binding"] == "pinned", do: params["version"] || "", else: nil

            %{
              "decision" => %{
                "ref" => params["decision_ref"] || "",
                "binding" => params["binding"] || "latest",
                "version" => version,
                "name" =>
                  if(blank?(params["decision_name"]), do: nil, else: params["decision_name"])
              },
              "inputs" => parse_feel_inputs(params),
              "promote" => parse_promote(params)
            }

          "bpmn:UserTask" ->
            %{
              "candidates" => parse_candidates(params),
              "exclusions" => parse_exclusions(params),
              "outcomes" => parse_outcomes(params),
              "timers" => parse_timers(params)
            }

          "bpmn:EndEvent" ->
            %{"outcome" => params["outcome"] || ""}

          # A flow's condition and a gateway's default are not ash: config —
          # handle_event/3 "update-config" carries them beside the config map.
          "bpmn:SequenceFlow" ->
            %{}

          "bpmn:ExclusiveGateway" ->
            %{}

          _ ->
            %{}
        end
      end

      # A service or send task carries exactly one binding — the compiler's
      # rule, mirrored here so what Apply writes can only ever be one: the
      # binding picker's mode decides which field is read, and the other binding
      # is authored empty. `binding_mode` rides in the config for the hook's
      # benefit and for the panel's own re-renders; moddle never sees it.
      defp service_task_config(params, actions, callables) do
        if params["binding_mode"] == "call" do
          %{
            "action" => "",
            "binding_mode" => "call",
            "call" => %{"ref" => params["call_ref"] || ""},
            "inputs" => parse_arg_inputs(params, "call_ref", callables),
            "promote" => parse_promote(params)
          }
        else
          %{
            "action" => params["action"] || "",
            "binding_mode" => "action",
            "call" => %{"ref" => ""},
            "inputs" => parse_arg_inputs(params, "action", actions),
            "promote" => parse_promote(params)
          }
        end
      end

      # One positional `inputs_from[]` per declared argument row, in the order the
      # panel rendered them — shared by both bindings, whose catalogue entries
      # carry the same `args` shape.
      defp parse_arg_inputs(params, ref_param, entries) do
        ref = params[ref_param] || ""

        case Enum.find(entries, fn entry -> to_string(entry.ref) == ref end) do
          nil ->
            []

          entry ->
            froms = pad(List.wrap(params["inputs_from"] || []), length(entry.args))

            entry.args
            |> Enum.zip_with(froms, fn arg, from -> {arg, from} end)
            |> Enum.reject(fn {_arg, from} -> blank?(from) end)
            |> Enum.map(fn {arg, from} -> %{"name" => to_string(arg.name), "from" => from} end)
        end
      end

      defp parse_feel_inputs(params) do
        names = List.wrap(params["inputs_name"] || [])
        froms = pad(List.wrap(params["inputs_from"] || []), length(names))

        names
        |> Enum.zip_with(froms, &%{"name" => &1, "from" => &2})
        |> Enum.reject(&(blank?(&1["name"]) or blank?(&1["from"])))
      end

      defp parse_promote(params) do
        names = List.wrap(params["promote_name"] || [])
        froms = pad(List.wrap(params["promote_from"] || []), length(names))
        required = pad(List.wrap(params["promote_required"] || []), length(names))

        [names, froms, required]
        |> Enum.zip_with(fn [name, from, req] ->
          %{"name" => name, "from" => from, "required" => to_string(req) == "true"}
        end)
        |> Enum.reject(&blank?(&1["name"]))
      end

      # The panel renders a blank row at the end of every list so entries can be
      # added, which means blank rows are the normal case and must be dropped
      # rather than written back as empty bindings.
      defp parse_candidates(params) do
        kinds = List.wrap(params["candidates_kind"] || [])
        ofs = List.wrap(params["candidates_of"] || [])

        kinds
        |> Enum.zip_with(pad(ofs, length(kinds)), &%{"kind" => &1, "of" => &2})
        |> Enum.reject(&(blank?(&1["kind"]) and blank?(&1["of"])))
      end

      defp parse_exclusions(params) do
        params["exclusions_who"]
        |> List.wrap()
        |> Enum.reject(&blank?/1)
        |> Enum.map(&%{"who" => &1})
      end

      defp parse_outcomes(params) do
        (params["outcomes_name"] || params["outcome"])
        |> List.wrap()
        |> Enum.map(&to_string/1)
        |> Enum.reject(&blank?/1)
      end

      defp parse_timers(params) do
        kinds = List.wrap(params["timers_kind"] || [])
        values = pad(List.wrap(params["timers_value"] || []), length(kinds))
        units = pad(List.wrap(params["timers_unit"] || []), length(kinds))

        [kinds, values, units]
        |> Enum.zip_with(fn [kind, value, unit] ->
          %{"kind" => kind, (unit || "hours") => parse_integer(value)}
        end)
        |> Enum.reject(&blank?(&1["kind"]))
      end

      defp parse_integer(nil), do: nil

      defp parse_integer(value) when is_binary(value) do
        case Integer.parse(String.trim(value)) do
          {int, _} -> int
          :error -> nil
        end
      end

      defp parse_integer(value) when is_integer(value), do: value
      defp parse_integer(_), do: nil

      defp pad(list, size) do
        list ++ List.duplicate(nil, max(size - length(list), 0))
      end

      defp blank?(nil), do: true
      defp blank?(value) when is_binary(value), do: String.trim(value) == ""
      defp blank?(_), do: false

      defp definition_status_class(:draft), do: "ash-bpmn-badge--warn"

      defp definition_status_class(:published), do: "ash-bpmn-badge--ok"

      defp definition_status_class(:retired), do: "ash-bpmn-badge--muted"
    end
  end

  @doc """
  Resolves a catalogue option (`:decisions` or `:actions`) into its entries.

  Accepts either `nil` (no catalogue configured — the panel falls back to free
  text) or a `{module, function, args}` tuple, which is called with the socket
  appended to `args`. Any failure degrades to an empty list rather than a broken
  page.

  Public and living here rather than in the `use`-injected module because the
  option is a compile-time constant in the generated module, so an inline `case` there
  leaves the tuple clause provably dead for every host that omits the option,
  and dialyzer rightly complains about it.
  """
  @spec catalogue(nil | {module(), atom(), list()}, Phoenix.LiveView.Socket.t()) :: list()
  def catalogue(nil, _socket), do: []

  def catalogue({module, function, args}, socket) do
    apply(module, function, args ++ [socket])
  rescue
    _ -> []
  end

  @doc """
  Resolves the `:decision_editor` option for one decision key into an href, or
  `nil` when the option is absent or the call fails.
  """
  @spec editor_href(nil | {module(), atom(), list()}, String.t(), Phoenix.LiveView.Socket.t()) ::
          String.t() | nil
  def editor_href(nil, _key, _socket), do: nil

  def editor_href({module, function, args}, key, socket) do
    apply(module, function, args ++ [key, socket])
  rescue
    _ -> nil
  end

  @doc """
  The scope the designer acts in: the tenant from the socket's assigns, and the
  actor from the `:actor` option when it is set, otherwise the `:current_user`
  assign (see `AshBpmn.Scope.from_assigns/1`).
  """
  @spec scope(nil | {module(), atom(), list()}, Phoenix.LiveView.Socket.t()) :: AshBpmn.Scope.t()
  def scope(nil, socket), do: AshBpmn.Scope.from_assigns(socket.assigns)

  def scope({module, function, args}, socket) do
    %{
      AshBpmn.Scope.from_assigns(socket.assigns)
      | actor: apply(module, function, args ++ [socket])
    }
  end

  @doc """
  Whether the scope's actor may run `action` on `subject`: `:ok`, or `{:error, message}` for
  the flash.

  Every event that writes asks this first, as the actor and **without** the engine's mark,
  so the answer comes from the host's own policies on its definition resource. The write
  that follows still goes through the engine scope, for the reads and changes inside the
  action; this check is what decides whether it happens at all.

  It fails closed. No actor is a refusal without asking, an answer of `:maybe` counts as
  no, and an authorization check that raises is a refusal that says why.
  """
  @spec authorize(Ash.Resource.t() | struct(), atom(), AshBpmn.Scope.t()) ::
          :ok | {:error, String.t()}
  def authorize(_subject, action, %AshBpmn.Scope{actor: nil}),
    do: {:error, "Nothing was #{past(action)}: you are not signed in."}

  def authorize(subject, action, %AshBpmn.Scope{actor: actor, tenant: tenant}) do
    if Ash.can?({subject, action}, actor, tenant: tenant, maybe_is: false) do
      :ok
    else
      {:error,
       "Nothing was #{past(action)}: you are not allowed to #{verb(action)} this process."}
    end
  rescue
    error ->
      {:error, "Nothing was #{past(action)}: #{Exception.message(error)}"}
  end

  defp verb(:create), do: "save"
  defp verb(:save_xml), do: "save"
  defp verb(:publish), do: "publish"
  defp verb(:discard), do: "discard"
  defp verb(action), do: to_string(action)

  defp past(:create), do: "saved"
  defp past(:save_xml), do: "saved"
  defp past(:publish), do: "published"
  defp past(:discard), do: "discarded"
  defp past(action), do: "done (#{action})"

  @doc """
  The starter document for a key that has nothing else to show: start → user task → end.

  It carries a diagram (`bpmndi:BPMNDiagram`) on purpose. bpmn-js draws from the diagram
  interchange section, not from the process semantics, so a document without one imports as
  "no diagram to display" and the author is left facing an empty canvas with an error.

  The key arrives from the route, so it is escaped for the attribute it lands in and reduced
  to XML name characters for the id.
  """
  @spec template_xml(String.t()) :: String.t()
  def template_xml(process_key) do
    name = process_key |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    id = "Process_" <> String.replace(process_key, ~r/[^A-Za-z0-9_.-]/u, "_")

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:bpmndi="http://www.omg.org/spec/BPMN/20100524/DI"
                       xmlns:dc="http://www.omg.org/spec/DD/20100524/DC"
                       xmlns:di="http://www.omg.org/spec/DD/20100524/DI"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_1"
                       targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="#{id}" name="#{name}" isExecutable="true">
        <bpmn2:startEvent id="Start_1" name="Start">
          <bpmn2:outgoing>Flow_1</bpmn2:outgoing>
        </bpmn2:startEvent>
        <bpmn2:userTask id="Task_1" name="Task">
          <bpmn2:extensionElements>
            <ash:taskConfig>
              <ash:candidates>
                <ash:candidate kind="user" of="actor"/>
              </ash:candidates>
              <ash:outcomes>
                <ash:outcome name="approve"/>
                <ash:outcome name="reject"/>
              </ash:outcomes>
            </ash:taskConfig>
          </bpmn2:extensionElements>
          <bpmn2:incoming>Flow_1</bpmn2:incoming>
          <bpmn2:outgoing>Flow_2</bpmn2:outgoing>
        </bpmn2:userTask>
        <bpmn2:endEvent id="End_1" name="End">
          <bpmn2:incoming>Flow_2</bpmn2:incoming>
        </bpmn2:endEvent>
        <bpmn2:sequenceFlow id="Flow_1" sourceRef="Start_1" targetRef="Task_1"/>
        <bpmn2:sequenceFlow id="Flow_2" sourceRef="Task_1" targetRef="End_1"/>
      </bpmn2:process>
      <bpmndi:BPMNDiagram id="BPMNDiagram_1">
        <bpmndi:BPMNPlane id="BPMNPlane_1" bpmnElement="#{id}">
          <bpmndi:BPMNShape id="Start_1_di" bpmnElement="Start_1">
            <dc:Bounds x="152" y="102" width="36" height="36"/>
          </bpmndi:BPMNShape>
          <bpmndi:BPMNShape id="Task_1_di" bpmnElement="Task_1">
            <dc:Bounds x="240" y="80" width="100" height="80"/>
          </bpmndi:BPMNShape>
          <bpmndi:BPMNShape id="End_1_di" bpmnElement="End_1">
            <dc:Bounds x="392" y="102" width="36" height="36"/>
          </bpmndi:BPMNShape>
          <bpmndi:BPMNEdge id="Flow_1_di" bpmnElement="Flow_1">
            <di:waypoint x="188" y="120"/>
            <di:waypoint x="240" y="120"/>
          </bpmndi:BPMNEdge>
          <bpmndi:BPMNEdge id="Flow_2_di" bpmnElement="Flow_2">
            <di:waypoint x="340" y="120"/>
            <di:waypoint x="392" y="120"/>
          </bpmndi:BPMNEdge>
        </bpmndi:BPMNPlane>
      </bpmndi:BPMNDiagram>
    </bpmn2:definitions>
    """
  end

  @doc """
  Resolves the `:baseline` option for one key into `%{xml:, version:, name:}`, or `nil` when
  the option is absent, answers nothing usable, or fails.

  A failure degrades to `nil` -- the template -- rather than a crashed page, and a save from
  there creates a draft of the scope's own, which is the same outcome as a host with no
  baselines at all.
  """
  @spec baseline(nil | {module(), atom(), list()}, String.t(), Phoenix.LiveView.Socket.t()) ::
          %{xml: String.t(), version: term(), name: term()} | nil
  def baseline(nil, _key, _socket), do: nil

  def baseline({module, function, args}, key, socket) do
    case apply(module, function, args ++ [key, socket]) do
      %{xml: xml} = found when is_binary(xml) and xml != "" ->
        %{xml: xml, version: Map.get(found, :version), name: Map.get(found, :name)}

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc """
  What the designer shows for a key the scope has stored nothing for: the `:baseline`,
  read-only, when the host offers one, and otherwise `template_xml/1`.
  """
  @spec unstored_view(nil | {module(), atom(), list()}, String.t(), Phoenix.LiveView.Socket.t()) ::
          %{
            origin: :baseline | :template,
            xml: String.t(),
            baseline: map() | nil,
            read_only: boolean()
          }
  def unstored_view(baseline_mfa, key, socket) do
    case baseline(baseline_mfa, key, socket) do
      nil -> %{origin: :template, xml: template_xml(key), baseline: nil, read_only: false}
      found -> %{origin: :baseline, xml: found.xml, baseline: found, read_only: true}
    end
  end

  @doc """
  Runs the `:customize` option for one key: `on_ok` (the designer reloading onto the new
  draft) once the host reports a draft exists, or an error flash saying why not.
  """
  @spec customize(
          nil | {module(), atom(), list()},
          String.t(),
          Phoenix.LiveView.Socket.t(),
          (Phoenix.LiveView.Socket.t() -> Phoenix.LiveView.Socket.t())
        ) :: Phoenix.LiveView.Socket.t()
  def customize(customize_mfa, key, socket, on_ok) do
    case run_customize(customize_mfa, key, socket) do
      :ok -> on_ok.(socket)
      {:error, message} -> Phoenix.LiveView.put_flash(socket, :error, message)
    end
  end

  defp run_customize(nil, _key, _socket),
    do: {:error, "This baseline cannot be customized from here."}

  defp run_customize({module, function, args}, key, socket) do
    case apply(module, function, args ++ [key, socket]) do
      {:ok, _draft} -> :ok
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, %{__exception__: true} = error} -> {:error, Exception.message(error)}
      other -> {:error, "Could not customize #{key}: #{inspect(other)}"}
    end
  end

  @doc false
  def __render__(assigns) do
    ~H"""
    <div id="ash-bpmn-designer-root" class="ash-bpmn-root">
      <%!-- Header bar --%>
      <div class="ash-bpmn-toolbar">
        <div class="ash-bpmn-row">
          <h1 class="ash-bpmn-heading">
            {assigns.definition && assigns.definition.name || assigns.definition_key}
          </h1>
          <span class="ash-bpmn-subtle">
            {assigns.definition_key}
          </span>
          <%= if assigns.definition do %>
            <span class="ash-bpmn-subtle">
              v{assigns.definition.version}
            </span>
            <span class={["ash-bpmn-badge", definition_status_class(assigns.definition.status)]}>
              {to_string(assigns.definition.status)}
            </span>
          <% end %>
          <%!-- No draft row yet: say what the canvas is showing instead. --%>
          <span :if={assigns.origin == :published} id="bpmn-origin" class="ash-bpmn-subtle">
            published v{assigns.latest_published.version} · saving starts a draft
          </span>
          <span :if={assigns.origin == :template} id="bpmn-origin" class="ash-bpmn-subtle">
            new · nothing is stored until you save
          </span>
          <span
            :if={assigns.origin == :baseline}
            id="bpmn-origin"
            class={["ash-bpmn-badge", definition_status_class(:published)]}
          >
            baseline{if assigns.baseline.version, do: " v#{assigns.baseline.version}"}
          </span>
        </div>

        <div class="ash-bpmn-row">
          <button
            type="button"
            id="bpmn-fit-btn"
            phx-click="fit"
            class="ash-bpmn-btn"
          >
            Fit
          </button>
          <%= if assigns.read_only do %>
            <button
              :if={assigns.can_customize}
              type="button"
              id="bpmn-customize-btn"
              phx-click="customize"
              class="ash-bpmn-btn ash-bpmn-btn--primary"
            >
              Customize
            </button>
          <% else %>
            <%!-- Only a stored draft can be discarded; a published definition is the record
                  of what ran and is retired, never deleted. --%>
            <button
              :if={assigns.origin == :draft and assigns.definition.status == :draft}
              type="button"
              id="bpmn-discard-btn"
              phx-click="discard"
              data-confirm="Discard this draft? Unpublished changes are lost."
              class="ash-bpmn-btn"
            >
              Discard draft
            </button>
            <button
              type="button"
              id="bpmn-revert-btn"
              phx-click="revert"
              class="ash-bpmn-btn"
            >
              Revert
            </button>
            <button
              type="button"
              id="bpmn-publish-btn"
              phx-click="publish"
              class="ash-bpmn-btn ash-bpmn-btn--primary"
            >
              Publish
            </button>
            <button
              type="button"
              id="bpmn-save-btn"
              phx-click="collect-xml"
              class="ash-bpmn-btn ash-bpmn-btn--primary"
            >
              Save
            </button>
          <% end %>
        </div>
      </div>

      <p :if={assigns.read_only} id="bpmn-baseline-note" class="ash-bpmn-subtle">
        You are looking at the baseline this key runs when nothing has been customized. It is
        read-only here; {if assigns.can_customize,
          do: "Customize makes an editable draft of your own from it.",
          else: "there is no way to customize it from this screen."}
      </p>

      <div class="ash-bpmn-body">
        <%!-- Main canvas area --%>
        <div class="ash-bpmn-col">
          <%!-- Errors surface: appears when the last save or publish produced
                compile errors, clears the moment one succeeds. Paths that name
                an element jump to it on the canvas. --%>
          <div id="ash-bpmn-errors" class="ash-bpmn-errors-wrap">
            <%= if assigns.errors != [] do %>
              <div class="ash-bpmn-errors">
                <div class="ash-bpmn-errors__head">
                  <h2 id="bpmn-errors-count" class="ash-bpmn-errors__title">
                    {length(assigns.errors)} {plural_word(length(assigns.errors))}
                  </h2>
                  <span class="ash-bpmn-errors__hint">
                    Fix these, then save or publish again.
                  </span>
                </div>
                <ul class="ash-bpmn-errors__list" role="list">
                  <li
                    :for={{error, idx} <- Enum.with_index(assigns.errors)}
                    id={"bpmn-error-#{idx}"}
                    class="ash-bpmn-errors__row"
                  >
                    <%= if jumpable_path?(error["path"]) do %>
                      <button
                        type="button"
                        id={"bpmn-error-jump-#{idx}"}
                        phx-click="focus-error"
                        phx-value-path={error["path"]}
                        title="Show this element in the diagram"
                        class="ash-bpmn-jump"
                      >
                        {error["path"]}
                      </button>
                    <% else %>
                      <span class="ash-bpmn-jump">
                        {error["path"] != "" && error["path"] || "process"}
                      </span>
                    <% end %>
                    <span class="ash-bpmn-errors__text">
                      {error["message"]}
                    </span>
                  </li>
                </ul>
              </div>
            <% end %>
          </div>

          <%!-- BPMN designer canvas.
               phx-update="ignore" is load-bearing: bpmn-js owns everything
               inside this element, and any LiveView patch — selecting a node
               re-renders the properties panel — would otherwise wipe the SVG
               the modeller drew. New XML reaches the canvas through the
               `load_xml` push_event, never through the DOM. --%>
          <div
            id="ash-bpmn-designer"
            class="ash-bpmn-canvas-col"
            phx-hook="AshBpmnDesigner"
            phx-update="ignore"
            data-xml={assigns.xml}
          >
            <div class="ash-bpmn-canvas ash-bpmn-canvas-frame">
            </div>
          </div>

          <%!-- Hidden forms for testability --%>
          <form id="ash-bpmn-save-form" phx-submit="save_xml_form" hidden>
            <input type="hidden" name="xml" />
          </form>
          <form id="ash-bpmn-publish-form" phx-submit="publish_form" hidden>
            <input type="hidden" name="xml" />
          </form>
        </div>

        <%!-- Properties panel --%>
        <div id="ash-bpmn-panel" class="ash-bpmn-panel">
          <%= if assigns.selected do %>
            <div class="ash-bpmn-panel__body">
              <h3 class="ash-bpmn-heading">
                {assigns.selected.name || assigns.selected.id}
              </h3>
              <p class="ash-bpmn-panel__sub">
                {assigns.selected.type} — {assigns.selected.id}
              </p>
              <%!-- phx-change keeps FEEL fields validated as they are typed;
                    Apply (phx-submit) still carries every field itself. --%>
              <form id={"config-form-#{assigns.selected.id}"} phx-submit="update-config" phx-change="validate-feel">
                <input type="hidden" name="element_id" value={assigns.selected.id} />
                <input type="hidden" name="type" value={assigns.selected.type} />

                <div class="ash-bpmn-field-group">
                  <label class="ash-bpmn-label" for="config-name">
                    Name
                  </label>
                  <input
                    id="config-name"
                    type="text"
                    name="name"
                    value={assigns.selected.name}
                    class="ash-bpmn-input"
                  />
                </div>

                <.node_config
                  selected={assigns.selected}
                  decisions={assigns[:decisions] || []}
                  actions={assigns[:actions] || []}
                  callables={assigns[:callables] || []}
                  decision_editor_href={assigns[:decision_editor_href]}
                  feel={assigns[:feel]}
                />

                <%!-- A baseline's panel is for reading what each node does; Apply would
                      change a canvas there is no way to save. --%>
                <button
                  :if={!assigns.read_only}
                  type="submit"
                  class="ash-bpmn-btn ash-bpmn-btn--primary ash-bpmn-btn--block"
                >
                  Apply
                </button>
              </form>
            </div>
          <% else %>
            <div class="ash-bpmn-panel__body ash-bpmn-subtle">
              Select a node to edit its properties.
            </div>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp definition_status_class(:draft), do: "ash-bpmn-badge--warn"

  defp definition_status_class(:published), do: "ash-bpmn-badge--ok"

  defp definition_status_class(:retired), do: "ash-bpmn-badge--muted"

  defp field_class, do: "ash-bpmn-input"

  defp label_class, do: "ash-bpmn-label"

  @doc false
  # The panel is prefilled from the selection's live `config`, and every list
  # renders one row per existing entry plus one blank row, so a submit can only
  # add — never silently drop what was already bound to the element.
  attr(:selected, :map, required: true)
  attr(:decisions, :list, default: [])
  attr(:actions, :list, default: [])
  # The `ash:call` dropdown's data: callables the configured domains expose,
  # each with its action's declared arguments.
  attr(:callables, :list, default: [])
  attr(:decision_editor_href, :any, default: nil)
  # Inline FEEL verdicts from the last phx-change, keyed "condition" and
  # "inputs:<row index>"; absent means "not validated yet".
  attr(:feel, :map, default: %{})

  # A sequence flow carries the gateway condition in its conditionExpression
  # child — the one FEEL expression the flow owns. The default flow of its
  # source gateway must not carry one, so that case reads instead of edits.
  def node_config(%{selected: %{type: "bpmn:SequenceFlow"}} = assigns) do
    assigns =
      assigns
      |> assign(:flow_condition, assigns.selected.config["condition"] || "")
      |> assign(:flow_default_of, assigns.selected.config["default_of"])

    ~H"""
    <%= if @flow_default_of do %>
      <div class="ash-bpmn-callout">
        <p class="ash-bpmn-hint">
          Default flow of <span class="ash-bpmn-mono">{@flow_default_of}</span>.
          The source gateway takes it when no condition matches, so it must not carry one.
        </p>
      </div>
      <%!-- Still submits an (empty) condition so Apply clears any condition
            the flow should not have kept. --%>
      <input type="hidden" name="condition" value="" />
    <% else %>
      <div class="ash-bpmn-field-group">
        <div class="ash-bpmn-spread">
          <label class={label_class()} for="config-condition">
            Condition (FEEL)
          </label>
          <span class="ash-bpmn-subtle">
            equality is =, not ==
          </span>
        </div>
        <textarea
          id="config-condition"
          name="condition"
          rows="3"
          placeholder='routing.tier = "high"'
          phx-debounce="300"
          class={[
            field_class(),
            "ash-bpmn-field--mono",
            feel_invalid?(@feel, "condition") && "ash-bpmn-field--invalid"
          ]}
          aria-invalid={if feel_invalid?(@feel, "condition"), do: "true"}
        >{@flow_condition}</textarea>
        <.feel_feedback id="condition-feel-feedback" state={@feel["condition"]} />
      </div>
    <% end %>
    """
  end

  # An exclusive gateway routes on its outgoing flows' conditions; the default
  # flow is the one taken when nothing matches. The compiler demands every
  # outgoing flow is conditioned or exactly one is the default — the panel
  # shows each flow's state so that rule reads at a glance.
  def node_config(%{selected: %{type: "bpmn:ExclusiveGateway"}} = assigns) do
    assigns =
      assigns
      |> assign(:gw_outgoing, List.wrap(assigns.selected.config["outgoing"] || []))
      |> assign(:gw_default, assigns.selected.config["default"] || "")

    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()} for="config-default-flow">
        Default flow
      </label>
      <select
        id="config-default-flow"
        name="default_flow"
        phx-change="panel-changed"
        class={field_class()}
      >
        <option value="" selected={@gw_default == ""}>— none —</option>
        <option :for={flow <- @gw_outgoing} value={flow["id"]} selected={flow["id"] == @gw_default}>
          {flow_option_label(flow)}
        </option>
      </select>
      <p class="ash-bpmn-hint">
        Taken when no condition matches. Every outgoing flow needs a condition, or exactly one
        must be the default — and the default must not also carry a condition.
      </p>

      <%= if @gw_outgoing != [] do %>
        <ul class="ash-bpmn-rows" role="list">
          <li :for={flow <- @gw_outgoing} class="ash-bpmn-row">
            <span class="ash-bpmn-subtle ash-bpmn-truncate">
              {flow_label(flow)}
            </span>
            <% {badge_text, badge_class} = flow_badge(flow, @gw_default) %>
            <span class={["ash-bpmn-badge", badge_class]}>
              {badge_text}
            </span>
          </li>
        </ul>
      <% end %>
    </div>
    """
  end

  # A service task and a send task are configured identically — exactly one
  # binding (the legacy action through the host's ActionInvoker, or a callable
  # declared on a configured domain), typed FEEL inputs, promoted signals — so
  # they share one panel branch. The binding picker offers both bindings the
  # compiler accepts; whichever is chosen, the rows below it are the selected
  # binding's declared arguments.
  def node_config(%{selected: %{type: type}} = assigns)
      when type in ["bpmn:ServiceTask", "bpmn:SendTask"] do
    action = assigns.selected.config["action"] || ""
    call_ref = call_ref(assigns.selected.config)

    mode =
      case assigns.selected.config["binding_mode"] do
        "call" -> "call"
        "action" -> "action"
        _ -> if blank?(call_ref), do: "action", else: "call"
      end

    callables = List.wrap(assigns.callables)

    entry =
      if mode == "call" do
        Enum.find(callables, fn c -> to_string(c.ref) == call_ref end)
      else
        Enum.find(assigns.actions, fn a -> to_string(a.ref) == action end)
      end

    arg_rows =
      if entry do
        Enum.map(entry.args, fn arg ->
          %{"arg" => arg, "value" => arg_input_value(assigns.selected.config["inputs"], arg.name)}
        end)
      else
        []
      end

    assigns =
      assigns
      |> assign(:svc_mode, mode)
      |> assign(:svc_action, action)
      |> assign(:svc_call_ref, call_ref)
      |> assign(:svc_callables, callables)
      |> assign(:svc_entry, entry)
      |> assign(:svc_arg_rows, arg_rows)
      |> assign(
        :svc_promote,
        rows(promote_signal_rows(assigns.selected.config["promote"]), %{
          "name" => "",
          "from" => "",
          "required" => "false"
        })
      )

    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()} for="config-binding-mode">Binding</label>
      <select
        id="config-binding-mode"
        name="binding_mode"
        phx-change="panel-changed"
        class={field_class()}
      >
        <option value="action" selected={@svc_mode != "call"}>Action (host invoker)</option>
        <option value="call" selected={@svc_mode == "call"}>Callable (ash:call)</option>
      </select>
      <p class="ash-bpmn-hint">
        Exactly one binding per task — picking one clears the other.
      </p>
    </div>

    <%= if @svc_mode == "call" do %>
      <div class="ash-bpmn-field-group">
        <label class={label_class()} for="config-call-ref">Callable</label>
        <%= if @svc_callables == [] do %>
          <p id="config-call-empty" class="ash-bpmn-hint">
            No actions are exposed to diagrams — declare <code>callables</code> on a domain.
          </p>
          <%= if @svc_call_ref != "" do %>
            <%!-- The stray ref stays visible and submittable: Apply must not
                  silently erase a binding the panel was shown, and the publish
                  error is the honest way out. --%>
            <input type="hidden" name="call_ref" value={@svc_call_ref} />
            <p class="ash-bpmn-note ash-bpmn-note--danger">
              '{@svc_call_ref}' is not declared by any configured domain.
            </p>
          <% end %>
        <% else %>
          <select
            id="config-call-ref"
            name="call_ref"
            phx-change="panel-changed"
            class={warn_class(@svc_entry != nil or @svc_call_ref == "")}
          >
            <option value="" selected={@svc_call_ref == ""}>— choose a callable —</option>
            <option :for={c <- @svc_callables} value={c.ref} selected={to_string(c.ref) == @svc_call_ref}>
              {c.label}
            </option>
          </select>
          <%= if @svc_call_ref != "" and @svc_entry == nil do %>
            <p class="ash-bpmn-note ash-bpmn-note--danger">
              '{@svc_call_ref}' is not declared by any configured domain.
            </p>
          <% end %>
        <% end %>
      </div>
    <% else %>
      <div class="ash-bpmn-field-group">
        <label class={label_class()} for="config-action">Action</label>
        <%= if @actions == [] do %>
          <input
            id="config-action"
            type="text"
            name="action"
            value={@svc_action}
            class={field_class()}
            placeholder="my_app.do_something"
          />
        <% else %>
          <%!-- A combobox, not a select: the catalogue's refs as a datalist
                under a text input — searchable, keyboard-navigable, and still
                writable with a ref that does not exist yet, because authoring
                runs ahead of the actions it binds (draft-first). The open
                input's price is that a typo is only warned about — the red
                treatment and the note below — and the compiler has the last
                word at publish. Options ride the panel markup, static for the
                catalogue's life: nothing is fetched per keystroke. --%>
          <input
            id="config-action"
            type="text"
            name="action"
            list="config-action-options"
            value={@svc_action}
            phx-change="panel-changed"
            phx-debounce="300"
            class={warn_class(@svc_entry != nil or @svc_action == "")}
            placeholder="my_app.do_something"
          />
          <datalist id="config-action-options">
            <option :for={a <- @actions} value={a.ref}>{a.label}</option>
          </datalist>
          <%= if @svc_action != "" and @svc_entry == nil do %>
            <p class="ash-bpmn-note ash-bpmn-note--danger">
              '{@svc_action}' is not in the action catalogue.
            </p>
          <% end %>
        <% end %>
      </div>
    <% end %>

    <%= if @svc_entry != nil do %>
      <div class="ash-bpmn-field-group">
        <label class={label_class()}>Arguments (FEEL)</label>
        <div :for={{row, idx} <- Enum.with_index(@svc_arg_rows)} class="ash-bpmn-rows">
          <div class="ash-bpmn-row">
            <span class="ash-bpmn-inline-label">
              {row["arg"].name}
            </span>
            <span class="ash-bpmn-subtle">{row["arg"].type}</span>
            <%= if row["arg"].allow_nil? == false do %>
              <span class="ash-bpmn-badge ash-bpmn-badge--muted">
                required
              </span>
            <% end %>
            <%= if row["arg"][:description] do %>
              <span class="ash-bpmn-subtle" title={row["arg"][:description]}>
                ⓘ
              </span>
            <% end %>
          </div>
          <input
            type="text"
            name="inputs_from[]"
            value={row["value"]}
            phx-debounce="300"
            class={[
              field_class(),
              feel_invalid?(@feel, "inputs:#{idx}") && "ash-bpmn-field--invalid"
            ]}
            placeholder="FEEL, e.g. routing.risk_tier"
          />
          <.feel_feedback id={"feel-feedback-inputs-#{idx}"} state={@feel["inputs:#{idx}"]} />
        </div>
      </div>
    <% end %>

    <.promote_rows promote={@svc_promote} />
    """
  end

  def node_config(%{selected: %{type: "bpmn:BusinessRuleTask"}} = assigns) do
    decision = assigns.selected.config["decision"] || AshBpmn.Web.DesignerLive.empty_decision()
    ref = decision["ref"] || ""
    entry = Enum.find(assigns.decisions, fn d -> to_string(d.key) == ref end)

    assigns =
      assigns
      |> assign(:brt_decision, decision)
      |> assign(:brt_entry, entry)
      |> assign(
        :brt_inputs,
        rows(assigns.selected.config["inputs"], %{"name" => "", "from" => ""})
      )
      |> assign(
        :brt_promote,
        rows(promote_signal_rows(assigns.selected.config["promote"]), %{
          "name" => "",
          "from" => "",
          "required" => "false"
        })
      )
      |> assign(:brt_editor_href, decision_editor_href(assigns.decision_editor_href, ref))

    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()} for="config-decision-ref">Decision</label>
      <%= if @decisions == [] do %>
        <input
          id="config-decision-ref"
          type="text"
          name="decision_ref"
          value={@brt_decision["ref"]}
          class={field_class()}
          placeholder="my_app.decision_key"
        />
      <% else %>
        <%!-- The decision twin of the service task's action combobox: the
              catalogue as datalist suggestions, manual entry kept for
              decisions that do not exist yet, warned-not-blocked when the ref
              matches nothing. --%>
        <input
          id="config-decision-ref"
          type="text"
          name="decision_ref"
          list="config-decision-ref-options"
          value={@brt_decision["ref"]}
          phx-change="panel-changed"
          phx-debounce="300"
          class={warn_class(@brt_entry != nil or @brt_decision["ref"] == "")}
          placeholder="my_app.decision_key"
        />
        <datalist id="config-decision-ref-options">
          <option :for={d <- @decisions} value={d.key}>{d.name || d.key}</option>
        </datalist>
        <%= if @brt_decision["ref"] != "" and @brt_entry == nil do %>
          <p class="ash-bpmn-note ash-bpmn-note--danger">
            '{@brt_decision["ref"]}' is not in the decision catalogue.
          </p>
        <% end %>
      <% end %>

      <%= if @brt_entry != nil do %>
        <div>
          <span class={["ash-bpmn-badge", decision_badge_class(@brt_entry)]}>
            {decision_badge_text(@brt_entry)}
          </span>
        </div>
        <%= if drift?(@brt_decision, @brt_entry) do %>
          <p class="ash-bpmn-note ash-bpmn-note--warn">
            Pinned to v{@brt_decision["version"]}; latest published is v{@brt_entry.latest_published_version}.
          </p>
        <% end %>
      <% end %>

      <%= if @brt_editor_href do %>
        <div>
          <a
            href={@brt_editor_href}
            target="_blank"
            rel="noopener"
            class="ash-bpmn-link"
          >
            Edit decision ↗
          </a>
        </div>
      <% end %>
    </div>

    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Binding</label>
      <select name="binding" phx-change="panel-changed" class={field_class()}>
        <option value="latest" selected={@brt_decision["binding"] != "pinned"}>latest</option>
        <option value="pinned" selected={@brt_decision["binding"] == "pinned"}>pinned</option>
      </select>
    </div>

    <%= if @brt_decision["binding"] == "pinned" do %>
      <div class="ash-bpmn-field-group">
        <label class={label_class()} for="config-decision-version">Version</label>
        <input
          id="config-decision-version"
          type="text"
          name="version"
          value={@brt_decision["version"]}
          class={field_class()}
          placeholder="3"
        />
      </div>
    <% end %>

    <%= if @brt_entry != nil and length(@brt_entry.decisions) > 1 do %>
      <div class="ash-bpmn-field-group">
        <label class={label_class()} for="config-decision-name">Decision name</label>
        <select id="config-decision-name" name="decision_name" class={field_class()}>
          <option
            :for={dec <- @brt_entry.decisions}
            value={dec.name}
            selected={dec.name == @brt_decision["name"]}
          >
            {dec.name}
          </option>
        </select>
      </div>
    <% end %>

    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Inputs</label>
      <div :for={{input, idx} <- Enum.with_index(@brt_inputs)} class="ash-bpmn-rows">
        <input
          type="text"
          name="inputs_name[]"
          value={input["name"]}
          class={field_class()}
          placeholder="name"
        />
        <input
          type="text"
          name="inputs_from[]"
          value={feel_text(input["from"])}
          phx-debounce="300"
          class={[
            field_class(),
            "ash-bpmn-mono",
            feel_invalid?(@feel, "inputs:#{idx}") && "ash-bpmn-field--invalid"
          ]}
          placeholder="FEEL from, e.g. subject.amount"
        />
        <.feel_feedback id={"feel-feedback-inputs-#{idx}"} state={@feel["inputs:#{idx}"]} />
      </div>
    </div>

    <.promote_rows promote={@brt_promote} />
    """
  end

  def node_config(%{selected: %{type: "bpmn:UserTask"}} = assigns) do
    assigns =
      assigns
      |> assign(
        :candidates,
        rows(assigns.selected.config["candidates"], %{"kind" => "", "of" => ""})
      )
      |> assign(:exclusions, rows(assigns.selected.config["exclusions"], %{"who" => ""}))
      |> assign(:outcomes, rows(assigns.selected.config["outcomes"], ""))
      |> assign(:timers, rows(assigns.selected.config["timers"], %{"kind" => "", "hours" => nil}))

    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Candidates</label>
      <div :for={candidate <- @candidates} class="ash-bpmn-rows">
        <input
          type="text"
          name="candidates_kind[]"
          value={candidate["kind"]}
          class={field_class()}
          placeholder="kind"
        />
        <input
          type="text"
          name="candidates_of[]"
          value={candidate["of"]}
          class={field_class()}
          placeholder="of (subject path)"
        />
      </div>
    </div>

    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Outcomes</label>
      <div class="ash-bpmn-rows">
        <input
          :for={outcome <- @outcomes}
          type="text"
          name="outcomes_name[]"
          value={outcome}
          class={field_class()}
          placeholder="approved"
        />
      </div>
    </div>

    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Exclusions</label>
      <div class="ash-bpmn-rows">
        <input
          :for={exclusion <- @exclusions}
          type="text"
          name="exclusions_who[]"
          value={exclusion["who"]}
          class={field_class()}
          placeholder="subject.created_by_id"
        />
      </div>
    </div>

    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Timers</label>
      <%!-- Unit is part of the row, not assumed: a timer written as days="7"
            would otherwise render blank in an hours-only field and be saved
            back without its duration. --%>
      <div :for={timer <- @timers} class="ash-bpmn-row">
        <input
          type="text"
          name="timers_kind[]"
          value={timer["kind"]}
          class={field_class()}
          placeholder="remind | escalate | expire"
        />
        <input
          type="text"
          name="timers_value[]"
          value={timer_value(timer)}
          class={[field_class(), "ash-bpmn-field--num"]}
          placeholder="24"
        />
        <select name="timers_unit[]" class={[field_class(), "ash-bpmn-field--unit"]}>
          <option
            :for={unit <- ~w(minutes hours days)}
            value={unit}
            selected={unit == timer_unit(timer)}
          >
            {unit}
          </option>
        </select>
      </div>
    </div>
    """
  end

  def node_config(%{selected: %{type: "bpmn:EndEvent"}} = assigns) do
    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()} for="config-outcome">Outcome</label>
      <input
        id="config-outcome"
        type="text"
        name="outcome"
        value={@selected.config["outcome"]}
        class={field_class()}
        placeholder="approved"
      />
    </div>
    """
  end

  def node_config(assigns) do
    ~H"""
    <p class="ash-bpmn-subtle">
      No configurable properties for this element type.
    </p>
    """
  end

  # One row per existing entry, plus a blank one to grow the list.
  defp rows(nil, blank), do: [blank]
  defp rows([], blank), do: [blank]
  defp rows(entries, blank), do: entries ++ [blank]

  # Promote rows arrive as %{name, from, required-boolean}; the panel renders
  # required as a select, so normalize to the "true"/"false" strings once.
  defp promote_signal_rows(nil), do: []

  defp promote_signal_rows(entries) when is_list(entries) do
    Enum.map(entries, fn signal ->
      %{
        "name" => signal["name"] || "",
        "from" => signal["from"] || "",
        "required" => promote_required_string(signal)
      }
    end)
  end

  defp promote_required_string(signal) do
    if signal["required"] in [true, "true", "1"], do: "true", else: "false"
  end

  # An input's from arrives as the raw attribute text from the modeller; older
  # snapshots may carry the compiled stored map, so accept both.
  defp feel_text(%{"text" => text}) when is_binary(text), do: text
  defp feel_text(text) when is_binary(text), do: text
  defp feel_text(_), do: ""

  defp arg_input_value(inputs, arg_name) when is_list(inputs) do
    Enum.find_value(inputs, "", fn input ->
      if input["name"] == to_string(arg_name), do: feel_text(input["from"])
    end)
  end

  defp arg_input_value(_, _), do: ""

  # The ash:call ref of a service/send config, blank when the task carries the
  # legacy action binding (or nothing) instead.
  defp call_ref(config) do
    case Map.get(config || %{}, "call") do
      %{"ref" => ref} when is_binary(ref) -> ref
      _ -> ""
    end
  end

  defp decision_editor_href(fun, ref) when is_function(fun, 1) and ref != "", do: fun.(ref)
  defp decision_editor_href(_, _), do: nil

  # A pinned binding is drifting when the pinned version is not the latest published one.
  defp drift?(%{"binding" => "pinned"} = decision, entry) do
    latest = entry.latest_published_version
    decision["version"] != "" and latest != nil and decision["version"] != to_string(latest)
  end

  defp drift?(_, _), do: false

  defp decision_badge_class(%{status: :published}), do: "ash-bpmn-badge--ok"

  defp decision_badge_class(_), do: "ash-bpmn-badge--warn"

  defp decision_badge_text(%{status: :published, latest_published_version: version})
       when version != nil,
       do: "published v#{version}"

  defp decision_badge_text(%{status: :published}), do: "published"
  defp decision_badge_text(_), do: "draft"

  # The error treatment when a catalogue is present but the reference is not
  # in it. Warn, don't block: the value stays in the field and Apply still
  # carries it — draft-first authoring means a ref may legitimately not exist
  # yet — and the compiler, not the panel, is what refuses a binding at publish.
  defp warn_class(true), do: field_class()
  defp warn_class(false), do: field_class() <> " ash-bpmn-field--invalid"

  attr(:promote, :list, required: true)

  defp promote_rows(assigns) do
    ~H"""
    <div class="ash-bpmn-field-group">
      <label class={label_class()}>Promote</label>
      <div :for={signal <- @promote} class="ash-bpmn-rows">
        <input
          type="text"
          name="promote_name[]"
          value={signal["name"]}
          class={field_class()}
          placeholder="signal name"
        />
        <input
          type="text"
          name="promote_from[]"
          value={signal["from"]}
          class={field_class()}
          placeholder="from (defaults to name)"
        />
        <select name="promote_required[]" class={field_class()}>
          <option value="false" selected={signal["required"] != "true"}>false</option>
          <option value="true" selected={signal["required"] == "true"}>true</option>
        </select>
      </div>
    </div>
    """
  end

  # The inline verdict under a FEEL field: the engine's message when the
  # expression will not parse, a quiet confirmation when it will, nothing at
  # all until the field has actually been validated.
  attr(:id, :string, required: true)
  attr(:state, :any, default: nil)

  defp feel_feedback(assigns) do
    ~H"""
    <%= case @state do %>
      <% {:error, message} -> %>
        <p id={@id} role="alert" class="ash-bpmn-note ash-bpmn-note--danger">
          {message}
        </p>
      <% :ok -> %>
        <p id={@id} class="ash-bpmn-note ash-bpmn-note--ok">
          Valid FEEL
        </p>
      <% _ -> %>
    <% end %>
    """
  end

  # A timer carries exactly one of minutes/hours/days; these pick whichever it is.
  @timer_units ~w(minutes hours days)

  defp timer_value(timer) do
    Enum.find_value(@timer_units, fn unit -> timer[unit] end)
  end

  defp timer_unit(timer) do
    Enum.find(@timer_units, "hours", fn unit -> timer[unit] end)
  end

  @doc """
  Normalizes compile errors to string-keyed maps.

  The compiler produces atom-keyed maps; the jsonb round-trip through the
  definition record hands them back with string keys. The errors surface and
  the highlight channel read one shape.
  """
  @spec normalize_errors(term()) :: [%{required(String.t()) => String.t()}]
  def normalize_errors(nil), do: []

  def normalize_errors(errors) when is_list(errors) do
    Enum.map(errors, fn
      %{} = error ->
        %{
          "path" => to_string(error[:path] || error["path"] || ""),
          "message" => to_string(error[:message] || error["message"] || "")
        }

      other ->
        %{"path" => "", "message" => to_string(other)}
    end)
  end

  # The compiler's synthetic paths — they name a problem, not an element on
  # the canvas.
  @non_element_paths ~w(process unknown xml)

  @doc false
  # The error paths that can name a canvas element. Ids that do not resolve
  # are skipped silently by the hook, so this can stay a plain allowlist.
  @spec error_element_ids(term()) :: [String.t()]
  def error_element_ids(errors) do
    errors
    |> normalize_errors()
    |> Enum.map(& &1["path"])
    |> Enum.reject(&(&1 in ["" | @non_element_paths]))
    |> Enum.uniq()
  end

  @doc false
  # The change-time mirror of the panel's submit-time parsing: it merges what
  # the form currently shows back into the selection WITHOUT dropping blank
  # rows. The submit parsers drop blank rows on purpose; dropping them at
  # change time would delete the row the user is typing into the moment a
  # validation re-render lands.
  @spec merge_panel_config(map(), map() | nil, list(), list()) :: map()
  def merge_panel_config(params, config, actions \\ [], callables \\ []) do
    config = config || %{}

    config =
      config
      |> merge_scalar(params, "action")
      |> merge_scalar(params, "outcome")
      |> merge_scalar(params, "condition")
      |> merge_scalar(params, "binding_mode")
      |> merge_default_flow(params)
      |> merge_call_ref(params)
      |> enforce_single_binding(params)

    config
    |> merge_decision(params)
    |> Map.put("inputs", merge_inputs(params, config, actions, callables))
    |> Map.put("promote", merge_promote(params, config))
    |> Map.put("candidates", merge_candidates(params, config))
    |> Map.put("exclusions", merge_exclusions(params, config))
    |> Map.put("outcomes", merge_outcomes(params, config))
    |> Map.put("timers", merge_timers(params, config))
  end

  defp merge_scalar(config, params, key) do
    if Map.has_key?(params, key), do: Map.put(config, key, params[key] || ""), else: config
  end

  # The form field is `default_flow`; the config the hook reads calls it
  # `default` — one rename, in one place.
  defp merge_default_flow(config, params) do
    if Map.has_key?(params, "default_flow") do
      Map.put(config, "default", params["default_flow"] || "")
    else
      config
    end
  end

  # The callable ref of the ash:call binding, the same merge-the-shown-field
  # contract every other scalar follows.
  defp merge_call_ref(config, params) do
    if Map.has_key?(params, "call_ref") do
      call = Map.get(config, "call") || empty_call()
      Map.put(config, "call", Map.put(call, "ref", params["call_ref"] || ""))
    else
      config
    end
  end

  # The binding picker's exactly-one rule, mirrored at change time: whichever
  # mode the panel is authoring, the other binding is cleared, so what Apply
  # eventually writes can only ever be one. The compiler polices what escapes;
  # the panel never authors both.
  defp enforce_single_binding(config, params) do
    case params["type"] do
      type when type in ["bpmn:ServiceTask", "bpmn:SendTask"] ->
        if service_binding_mode(params, config) == "call" do
          Map.put(config, "action", "")
        else
          Map.put(config, "call", empty_call())
        end

      _ ->
        config
    end
  end

  # Which binding a service/send panel is authoring: the picker's own value
  # when the change carried it, then the persisted pick, then whatever the
  # live config implies. A missing key must not guess "action" for a task the
  # XML bound with ash:call.
  defp service_binding_mode(params, config) do
    params["binding_mode"] || config["binding_mode"] ||
      if(blank?(call_ref(config)), do: "action", else: "call")
  end

  defp merge_decision(config, params) do
    keys = [
      {"decision_ref", "ref"},
      {"binding", "binding"},
      {"version", "version"},
      {"decision_name", "name"}
    ]

    if Enum.any?(keys, fn {param, _key} -> Map.has_key?(params, param) end) do
      decision =
        Enum.reduce(keys, Map.get(config, "decision") || empty_decision(), fn {param, key}, acc ->
          if Map.has_key?(params, param), do: Map.put(acc, key, params[param] || ""), else: acc
        end)

      Map.put(config, "decision", decision)
    else
      config
    end
  end

  defp merge_inputs(params, config, actions, callables) do
    cond do
      params["type"] in ["bpmn:ServiceTask", "bpmn:SendTask"] ->
        if service_binding_mode(params, config) == "call" do
          merge_arg_inputs(params, "call_ref", callables, config)
        else
          merge_arg_inputs(params, "action", actions, config)
        end

      Map.has_key?(params, "inputs_name") ->
        names = List.wrap(params["inputs_name"] || [])
        froms = pad(List.wrap(params["inputs_from"] || []), length(names))

        names
        |> Enum.zip_with(froms, fn name, from -> %{"name" => name || "", "from" => from || ""} end)

      true ->
        Map.get(config, "inputs") || []
    end
  end

  # The change-time mirror of the arg rows: blank froms are KEPT, or the row
  # the user is typing into disappears under the validation re-render.
  defp merge_arg_inputs(params, ref_param, entries, config) do
    ref = params[ref_param] || ""
    entry = Enum.find(entries, fn e -> to_string(e.ref) == ref end)

    if entry != nil and Map.has_key?(params, "inputs_from") do
      froms = pad(List.wrap(params["inputs_from"] || []), length(entry.args))

      entry.args
      |> Enum.zip_with(froms, fn arg, from ->
        %{"name" => to_string(arg.name), "from" => from || ""}
      end)
    else
      Map.get(config, "inputs") || []
    end
  end

  defp merge_promote(params, config) do
    if Map.has_key?(params, "promote_name") do
      names = List.wrap(params["promote_name"] || [])
      froms = pad(List.wrap(params["promote_from"] || []), length(names))
      required = pad(List.wrap(params["promote_required"] || []), length(names))

      [names, froms, required]
      |> Enum.zip_with(fn [name, from, req] ->
        %{"name" => name || "", "from" => from || "", "required" => to_string(req) == "true"}
      end)
    else
      Map.get(config, "promote") || []
    end
  end

  defp merge_candidates(params, config) do
    if Map.has_key?(params, "candidates_kind") do
      kinds = List.wrap(params["candidates_kind"] || [])
      ofs = pad(List.wrap(params["candidates_of"] || []), length(kinds))

      kinds
      |> Enum.zip_with(ofs, fn kind, of -> %{"kind" => kind || "", "of" => of || ""} end)
    else
      Map.get(config, "candidates") || []
    end
  end

  defp merge_exclusions(params, config) do
    if Map.has_key?(params, "exclusions_who") do
      params["exclusions_who"]
      |> List.wrap()
      |> Enum.map(&%{"who" => &1 || ""})
    else
      Map.get(config, "exclusions") || []
    end
  end

  defp merge_outcomes(params, config) do
    if Map.has_key?(params, "outcomes_name") do
      params["outcomes_name"]
      |> List.wrap()
      |> Enum.map(&(&1 || ""))
    else
      Map.get(config, "outcomes") || []
    end
  end

  defp merge_timers(params, config) do
    if Map.has_key?(params, "timers_kind") do
      kinds = List.wrap(params["timers_kind"] || [])
      values = pad(List.wrap(params["timers_value"] || []), length(kinds))
      units = pad(List.wrap(params["timers_unit"] || []), length(kinds))

      existing = Map.get(config, "timers") || []

      [kinds, values, units]
      |> Enum.zip_with(fn [kind, value, unit] ->
        %{"kind" => kind || "", (unit || "hours") => parse_integer(value)}
      end)
      |> Enum.with_index()
      |> Enum.map(fn {row, index} ->
        # The panel edits kind and a whole-unit delay. What it does not show -- a date or a
        # duration expression, ifPast, until, a signal -- is carried over from the timer at the
        # same position, so editing a row never silently drops what the diagram said.
        kept =
          existing
          |> Enum.at(index, %{})
          |> Map.take(~w(duration date cycle signal ifPast until))

        Map.merge(kept, row)
      end)
    else
      Map.get(config, "timers") || []
    end
  end

  @doc false
  # Validates every FEEL expression the panel is editing — a gateway condition,
  # or the `from` of each declared input row — through the one FEEL seam the
  # package has. Blank fields are absent from the map: blank means "no
  # expression", not "invalid".
  @spec validate_feel(%{optional(any()) => any()}) :: %{
          optional(String.t()) => :ok | {:error, String.t()}
        }
  def validate_feel(%{type: "bpmn:SequenceFlow", config: config}) do
    case validate_feel_field(config["condition"]) do
      nil -> %{}
      result -> %{"condition" => result}
    end
  end

  def validate_feel(%{type: type, config: config})
      when type in ["bpmn:BusinessRuleTask", "bpmn:ServiceTask", "bpmn:SendTask"] do
    config
    |> Map.get("inputs")
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.flat_map(fn {input, idx} ->
      case validate_feel_field(feel_text(input["from"])) do
        nil -> []
        result -> [{"inputs:#{idx}", result}]
      end
    end)
    |> Map.new()
  end

  def validate_feel(_other), do: %{}

  defp validate_feel_field(source) when is_binary(source) do
    if blank?(source) do
      nil
    else
      case AshBpmn.Feel.compile(source) do
        {:ok, _stored} -> :ok
        {:error, message} -> {:error, equality_note(source, message)}
      end
    end
  end

  defp validate_feel_field(_other), do: nil

  # The engine's parse errors are terse ("expected expression"); a `==` in the
  # source is the one mistake whose cause the panel can name with confidence.
  defp equality_note(source, message) do
    if String.contains?(source, "==") do
      message <> " — FEEL equality is =, not =="
    else
      message
    end
  end

  # ── Panel display helpers ─────────────────────────────────────────────

  defp feel_invalid?(feel, key), do: match?({:error, _message}, feel[key])

  defp plural_word(1), do: "problem"
  defp plural_word(_count), do: "problems"

  defp jumpable_path?(path), do: path != "" and path not in @non_element_paths

  defp flow_label(flow) do
    if blank?(flow["name"]), do: flow["id"], else: flow["name"]
  end

  defp flow_option_label(flow) do
    flow_label(flow) <>
      if flow["condition"], do: " — has condition", else: " — no condition"
  end

  # The state each outgoing flow is in, against the chosen default: green is a
  # conditioned flow, indigo the default, amber an unconditioned flow the
  # compiler will refuse at publish, red the impossible combination.
  defp flow_badge(flow, default_id) do
    cond do
      flow["id"] == default_id and flow["condition"] ->
        {"default + condition", "ash-bpmn-badge--danger"}

      flow["id"] == default_id ->
        {"default", "ash-bpmn-badge--info"}

      flow["condition"] ->
        {"condition", "ash-bpmn-badge--ok"}

      true ->
        {"no condition", "ash-bpmn-badge--warn"}
    end
  end

  defp pad(list, size) do
    list ++ List.duplicate(nil, max(size - length(list), 0))
  end

  defp parse_integer(nil), do: nil

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(_), do: nil

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_), do: false

  @doc """
  Normalizes the `config` payload the designer hook sends with a selection into
  a string-keyed map with every list present.
  """
  @spec normalize_config(map() | nil) :: map()
  def normalize_config(nil), do: empty_config()

  def normalize_config(config) when is_map(config) do
    config
    |> then(&Map.merge(empty_config(), &1))
    |> Map.put("decision", normalize_decision(Map.get(config, "decision")))
    |> Map.put("call", normalize_call(Map.get(config, "call")))
  end

  @doc false
  # The parts of a user task's ash:taskConfig the panel shows no fields for, carried from the
  # element as it was read into the config Apply writes back, so Apply never erases them. Today
  # that is `ash:schedule` (DESIGN.md §11.5). Only for the element the panel has selected.
  @spec carry_unedited(map(), map(), map() | nil) :: map()
  def carry_unedited(config, %{"type" => "bpmn:UserTask"} = params, %{id: id} = selected)
      when is_map(config) do
    if (params["element_id"] || params["id"]) == id and is_map(selected.config) and
         is_map(selected.config["schedule"]) do
      Map.put(config, "schedule", selected.config["schedule"])
    else
      config
    end
  end

  def carry_unedited(config, _params, _selected), do: config

  @doc false
  # The decision binding of a businessRuleTask, with every key the panel reads.
  def empty_decision do
    %{"ref" => "", "binding" => "latest", "version" => "", "name" => ""}
  end

  defp normalize_decision(nil), do: empty_decision()

  defp normalize_decision(decision) when is_map(decision),
    do: Map.merge(empty_decision(), decision)

  @doc false
  # The ash:call binding of a service/send task, with every key the panel reads.
  def empty_call do
    %{"ref" => ""}
  end

  defp normalize_call(nil), do: empty_call()

  defp normalize_call(call) when is_map(call), do: Map.merge(empty_call(), call)

  defp empty_config do
    %{
      "action" => "",
      "outcome" => "",
      "decision" => empty_decision(),
      "call" => empty_call(),
      "candidates" => [],
      "exclusions" => [],
      "outcomes" => [],
      "timers" => [],
      "inputs" => [],
      "promote" => [],
      # Gateway condition / default-flow vocabulary: the flow's FEEL condition,
      # the gateway it is the default of, and the gateway's outgoing flows.
      "condition" => "",
      "default_of" => nil,
      "default" => "",
      "outgoing" => []
    }
  end

  @doc """
  Builds the callable catalogue the service/send panel's `ash:call` mode offers.

  Walks the configured ash domains (`AshBpmn.Runtime.DomainResolver.domains/0`
  — the same allowlist publish verification and the runtime resolve refs
  against), reads each domain's declared `callables`, and renders each as the
  diagram spelling `"Domain.name"` with the callable's action arguments
  introspected alongside: `%{ref, label, description, args}`, the same entry
  shape the action catalogue uses, so the panel's argument rows render
  identically for both bindings.

  Total: a domain that cannot be introspected is skipped, not fatal — a broken
  callable degrades the dropdown by one entry, and an unreachable domain list
  degrades it to the panel's quiet empty state. Never a raise, never the engine.
  """
  @spec callable_entries() :: [map()]
  def callable_entries do
    AshBpmn.Runtime.DomainResolver.domains()
    |> Enum.flat_map(fn domain ->
      domain
      |> AshBpmn.Domain.callables()
      |> Enum.map(&callable_entry(domain, &1))
      |> Enum.reject(&is_nil/1)
    end)
  rescue
    _ -> []
  end

  # One dropdown row per declared callable. The arguments come through the same
  # `AshBpmn.Catalogue.AshActions` builder the action catalogue uses, so the
  # type labels and required badges cannot drift between the two bindings.
  defp callable_entry(domain, callable) do
    args =
      AshBpmn.Catalogue.AshActions.entries([
        {callable.name, callable.resource, callable.action}
      ])
      |> hd()
      |> Map.get(:args)

    name = Atom.to_string(callable.name)
    description = callable.description

    %{
      # `inspect`, not interpolation: a module's string form carries the
      # `Elixir.` prefix, and the diagram spelling — what callable?/2 resolves
      # and the compiler verifies — has none.
      ref: "#{inspect(domain)}.#{callable.name}",
      label: callable_label(name, description),
      description: description,
      args: args
    }
  rescue
    # A callable whose action no longer introspects (stale compile, renamed
    # action) is absent from the dropdown — which is also what publish will
    # say about any diagram still spelling it.
    _ -> nil
  end

  defp callable_label(name, nil), do: name
  defp callable_label(name, description), do: name <> " — " <> description
end
