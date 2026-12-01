<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# The designer

The designer is [bpmn-js] — the Camunda-maintained, bpmn.io-licensed modeller that
every embeddable BPMN editor ultimately is — wrapped in a LiveView hook and a
server-rendered properties panel. This page is how to embed it, how the `ash:`
bindings work, and the one licence obligation you cannot skip.

![The designer editing a draft process](../assets/designer.png)

The canvas is bpmn-js. The header is the definition's identity — key, version,
and whether you are looking at a draft or a published version — plus the
actions: fit, revert to the stored draft, save, publish, and, on a stored draft
only, discard draft. On a read-only baseline the header offers fit and, when the
host configures `:customize`, Customize instead. The right-hand
column is the properties panel, empty until something is selected.

Every screenshot on this page comes from the demo app in `dev/`, which is a real
Phoenix application mounting these LiveViews against Postgres. `mix dev.setup &&
mix dev.assets && mix dev.server` runs it; `node dev/screenshots/capture.mjs`
regenerates these images.

## Embedding in a Phoenix app

The hook ships as plain ESM in the package (`priv/js/ash_bpmn_designer.js`), the
same pattern ash_a2ui uses. Your app owns the npm dependency so the designer
shares your bundle's diagram-js instance rather than shipping a second one.

```jsonc
// assets/package.json
{ "dependencies": { "bpmn-js": "^18.0.0" } }
```

```js
// assets/js/app.js
import {AshBpmnDesigner, AshBpmnViewer} from "../../deps/ash_bpmn/priv/js/ash_bpmn_designer.js"

let liveSocket = new LiveSocket("/live", Socket, {
  hooks: {AshBpmnDesigner, AshBpmnViewer}
})
```

The hook imports bpmn-js and its stylesheets itself, plus `ash_bpmn.css` for the
markers the viewer paints on live nodes; esbuild resolves bpmn-js from your
`assets/node_modules`. Because the hook lives in `deps/`, point your bundler's
module resolution at your app: `NODE_PATH=deps:assets/node_modules`, the same
setting a generated Phoenix app already uses. `dev/assets/package.json` in this
repo is a working example. Two LiveViews are wrapped by host modules:

```elixir
defmodule MyAppWeb.Bpmn.DesignerLive do
  use AshBpmn.Web.DesignerLive,
    domain: MyApp.Bpmn,
    process: "access_request",
    actor: {MyAppWeb.Bpmn.Helpers, :current_actor, []},

    # Optional catalogues. Each is an {module, function, args} tuple called as
    # module.function(args ++ [socket]); a failure is swallowed and the panel
    # falls back to free text.
    decisions: {MyAppWeb.Bpmn.Catalogue, :decisions, []},
    actions: {MyAppWeb.Bpmn.Catalogue, :actions, []},
    decision_editor: {MyAppWeb.Bpmn.Catalogue, :decision_editor, []}
end
```

### Who may write

Mounting the designer is your router's check. Every event that writes is
checked again, because a LiveView event is a request of its own: before a save,
a publish, a discard or a Customize, the designer asks `Ash.can?/3` whether the
actor may run that action of your definition resource — `:create` for a first
save and for Customize, and `:save_xml`, `:publish` or `:discard` on the draft.
The actor is what `:actor` resolves, or the `:current_user` assign without it.

The question is asked without the engine's context mark, so the engine bypass
the resource macro emits does not answer it; your policies do. Grant authoring
to the people who may author:

```elixir
defmodule MyApp.Bpmn.Definition do
  use AshBpmn.Resources.Definition, domain: MyApp.Bpmn, repo: MyApp.Repo

  policies do
    policy action([:create, :save_xml, :publish, :discard]) do
      authorize_if actor_attribute_equals(:role, :process_author)
    end
  end
end
```

With no actor, or an answer that is not a plain yes, the event writes nothing
and the flash says why.

The catalogues are what turn the properties panel from a set of blank text
fields into a set of choices. A decision entry carries the key, its publish
status, and the named decisions inside it; an action entry carries the
`ActionInvoker` ref plus the arguments the host's action actually declares, so
the panel renders one read-only hint and one FEEL input per argument instead of
asking the modeller to spell argument names from memory. `decision_editor`
receives a decision key and the socket and answers with an href (or nil), which
becomes an "Edit decision ↗" link that opens your DMN editor beside the
designer. `AshBpmn.Catalogue.AshActions.entries/1` builds the action catalogue
straight from a list of `{ref, resource, action}` triples; the allowlist is
code, so an entry naming an action that does not exist raises at boot, not in
front of a modeller.

A catalogue turns its field into a **combobox** rather than a select: the
entries render as a native `<datalist>` under a text input, so the field is
searchable and keyboard-navigable, and still writable with a ref that does not
exist yet — authoring runs ahead of the actions and decisions it binds. The
open input is warn-not-block by design: a value matching no entry takes the
error styling and a note, but Apply carries it anyway, and publish-time
verification is the gate. The options travel with the panel markup, static for
the catalogue's life — nothing is fetched per keystroke. No option means the
old behaviour: plain free-text inputs.

The canvas is the client's; the properties panel is the server's. When you select
an element, the hook pushes `selection_changed` — carrying the element's current
`ash:` binding, read out of the modeller — and the LiveView renders the
appropriate form.

![A user task selected, showing its candidates, outcomes, exclusions and timers](../assets/designer-user-task.png)

For a user task that is candidates, outcomes, exclusions and timers; every list
shows one row per existing entry plus a blank row to add another. The panel is
populated from the canvas rather than from the last-saved XML, and that matters:
edits come back as `apply_config` and the hook rewrites the element's
`extensionElements` from scratch via moddle — never merged, so a panel that
rendered blanks over a configured task would erase it on Apply.

A service task has exactly one required binding plus the typed inputs and
promotions; the panel narrows to those:

![A service task selected, showing only its action reference](../assets/designer-service-task.png)

## The hooks module

Importing `priv/js/ash_bpmn_designer.js` pulls bpmn-js into whatever bundle
imports it. If you would rather register the hooks from one place — or fetch
their code only on first use — the package also ships `priv/js/hooks.js`. It
has **no top-level imports**: importing it never pulls in bpmn-js or any other
hook dependency, and it needs no bundler tricks of its own. It exports `hooks`,
mapping each hook's registered name (its `phx-hook` value) to the events it
handles and a `load` that fetches its code:

```js
import {hooks} from "../../deps/ash_bpmn/priv/js/hooks.js"
```

An eager host resolves every `load` once and registers the results — the same
hook objects the direct import above produces:

```js
const allHooks = Object.fromEntries(
  await Promise.all(Object.entries(hooks).map(async ([n, h]) => [n, await h.load()]))
)

let liveSocket = new LiveSocket("/live", Socket, { hooks: allHooks })
```

A lazy host wraps each `load`: until the code arrives the wrapper cannot be
handed events, so in `mounted()` it subscribes to every name in `hook.events`
and buffers what arrives, loads the code on the first event, and replays the
buffer into the real hook. `events` exists for exactly this subscription, and
the package's test suite checks it against the hook sources, so a host can
trust the list. The direct import stays the simplest registration — the hooks
module is an addition, not a replacement.

## Business rule tasks in the panel

A `businessRuleTask` gets the fullest panel, because it carries the most
vocabulary. With a `decisions` catalogue configured, the decision reference is
a combobox — the catalogue as suggestions under a text input, still writable
with a ref that does not exist yet — the resolved entry shows a status badge
(`draft`, or `published vN`), and
a `binding="pinned"` whose version is not the latest published one gets a drift
note saying so — a pin that has quietly fallen behind is exactly the kind of
thing a modeller should not have to discover in the XML. When the key lists more
than one decision, a second select picks which one; with one, there is nothing
to pick. The inputs and promote rows follow the same blank-row convention as a
user task's lists. Every panel field round-trips: the `apply_config` payload
carries the decision elements back out, so Apply rebuilds the element's
`extensionElements` with everything it was shown and erases nothing.

## Typed inputs and promotions on service and send tasks

A `serviceTask` — and a `sendTask`, which is the same node with a different
icon — takes the same declared-inputs and promoted-signals vocabulary a
business rule task has, as siblings of `ash:taskConfig`:

```xml
<bpmn2:serviceTask id="Record" name="Record">
  <bpmn2:extensionElements>
    <ash:taskConfig action="record_risk"/>
    <ash:inputs>
      <ash:input name="risk_tier" from="routing.risk_tier"/>
    </ash:inputs>
    <ash:promote>
      <ash:signal name="granted_role" from="role"/>
    </ash:promote>
  </bpmn2:extensionElements>
</bpmn2:serviceTask>
```

The engine evaluates the inputs with FEEL against the same context a decision
call sees (`subject`, `task`, `routing`, and your `assigns`) and passes the
resulting map to the invoker as `ctx[:inputs]`. When the invoker answers with
`{:ok, map}`, the declared signals are lifted from that map onto the token under
exactly the gating a decision result goes through — scalars only, names and
values bounded — so a gateway further on reads `routing.<signal>` the same way
it reads a decision's promotion. `:ok`, or a non-map result, promotes nothing.
A `sendTask` dispatches through the identical path: it is a service task whose
icon matches what it does.

With an `actions` catalogue configured, the panel renders one row per argument
the host's action actually declares — name, type, a required badge, a tooltip
with the argument's description — and each filled row is persisted as an
ordinary `ash:input` whose name is the argument's name. The catalogue is a
convenience for authoring; the compiler still verifies nothing about it except
that what was written is valid FEEL.

Save asks the hook for `saveXML({format: true})` and stores the document; publish
runs the compiler and, on success, freezes the version.

## The `ash:` namespace

BPMN's extension mechanism is `extensionElements` plus a namespace — the standard
way vendors from Camunda to Flowable attach execution bindings to a diagram.
`ash:` uses it for exactly the things a process needs from Ash:

| Element | On | Carries |
|---|---|---|
| `ash:taskConfig action="..."` | serviceTask, sendTask | the `ActionInvoker` reference |
| `ash:call ref="Domain.name"` | serviceTask, sendTask | a callable declared in a domain's `callables` block (`AshBpmn.Domain`); the alternative to `ash:taskConfig action=`, never both |
| `ash:process key binding? version?` | callActivity | the key of the published child process to start: `binding` is `latest` (the default) or `pinned` (a pin requires `version`, and starts that version while it stays published) |
| `ash:subscribe resource action correlate match` | intermediateCatchEvent with a message definition, receiveTask | the host event the token waits for; on a conditional catch only `resource` is read |
| `ash:taskConfig` | userTask | candidates, exclusions, outcomes, timers |
| `ash:taskConfig outcome="..."` | endEvent | the instance outcome |
| `ash:decision ref binding name?` | businessRuleTask | the decision reference: `binding` is `latest` or `pinned` (a pin requires `version`); `name` names the decision inside a multi-decision key |
| `ash:inputs` > `ash:input name from` | businessRuleTask, serviceTask, sendTask | a declared FEEL input, evaluated by the engine before the call |
| `ash:promote` > `ash:signal name from? required?` | businessRuleTask, serviceTask, sendTask | a named scalar lifted onto the token's routing; `from` defaults to the signal's own name, `required` defaults to false |
| `ash:outcome name` | userTask config | one allowed decision value |
| `ash:candidate kind="..." of="..."` | userTask config | a resolver clause (opaque to the library) |
| `ash:exclusion who="..."` | userTask config | a maker-checker subtraction |
| `ash:timer kind hours/days/minutes/duration/date ifPast until signal` | userTask config | remind / escalate / expire, at a delay or a moment computed from the case |

Not everything executable needs an `ash:` binding. A timer catch event carries
its whole configuration in plain BPMN — a `bpmn:timerEventDefinition` holding a
`bpmn:timeDuration` — and a terminate end event is a
`bpmn:terminateEventDefinition` on the end event and nothing more. Both are drawn
with bpmn-js's own replace menu, which is the point: an element BPMN already
spells, and every modelling tool already writes, is not worth respelling in a
vendor namespace only this engine can read.

Candidate and exclusion specs are **opaque strings** to ash_bpmn. `kind="manager_of"
of="subject.created_by_id"` means whatever your `AshBpmn.AssignmentResolver` says
it means — the library refuses to know what a manager is, for the same reason it
refuses to know what an approval policy is: both are domain, and domain lives in
the host.

Because bpmn-moddle drops namespaces it has no descriptor for, the hook registers
a moddle descriptor for the full `ash:` vocabulary. The compiler accepts exactly
that vocabulary and nothing more — an unknown `ash:` attribute is a compile error
naming the element, which is typo protection, not pedantry: a designer-typed
`candiates` element that silently vanished would be indistinguishable from an
unassigned task until nobody's task list showed it.

The descriptor declares `xml: { tagAlias: "lowerCase" }`, the same way
camunda-bpmn-moddle does, because the elements are written `<ash:taskConfig>` and
the moddle type is `TaskConfig`. This is not cosmetic: without the alias moddle
reports every `ash:` element as unparsable content and drops it, so the modeller
loads a diagram with no bindings and saves one with the bindings gone — the exact
silent-divergence failure the one-artifact rule exists to prevent. If you fork the
descriptor, keep the alias.

## Versioning and the designer

The designer edits the **draft** row of a definition key. Opening it writes
nothing: the draft row is created by the first save, from the XML being saved.
Publish freezes the draft as a new version; the designer then shows the published
XML, and the next save starts a new draft from it. A draft can be discarded
(`discard/1` on the definition resource, or Discard draft in the header);
published and retired versions cannot.
In-flight instances are untouched — they pin the version they started. The
instance viewer renders the pinned version's graph, not the latest draft, which
means what an operator sees is what the instance is actually executing.

## The watermark

bpmn-js is not MIT. It is MIT **plus one clause**: the "Powered by bpmn.io"
watermark that renders on the canvas must not be removed or changed, must stay
fully visible, and must not be overlapped by other elements.

For an internal tool this is a shrug. For a white-labelled product shipped to
enterprise customers it is a procurement conversation. ash_bpmn leaves the
watermark untouched, and so must you — hiding it is a licence violation, not a
styling choice. Plan the bottom-right corner of your canvas accordingly.

[bpmn-js]: https://github.com/bpmn-io/bpmn-js
