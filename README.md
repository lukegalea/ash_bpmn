<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshBpmn

<!-- package-card:overview:start -->

Approvals and business processes for Ash: draw the process in BPMN, publish it as an immutable version, and let a durable engine run it over Postgres and Oban.

- **Status:** early. 0.x and git only. The engine is tested against real Postgres.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** a rule, a decision table or a constraint. It walks a path someone drew. Every decision on the path belongs to a table, a rule or a person.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Start with one approval. There is no diagram; the change is the whole integration:

```elixir
# Your resource. The change is the entire integration.
create :submit do
  accept [:role_id, :justification]
  change AshBpmn.Changes.RequireApproval,
    key: "access_request.grant",
    name: "Approve access request",
    outcomes: [:approved, :rejected],
    candidates: [{:manager_of, "subject.created_by_id"}],  # your resolver says who that is
    excluding: ["subject.created_by_id"],             # nobody approves their own request
    on_complete: %{approved: "provision_access"},    # your invoker runs it after
    escalate_in: [hours: 24],
    expire_in: [days: 7]
end
```

You get the work item, the people who may take it, delegation, reminders, escalation, expiry and a log of who decided
what. The person who raised the request is left out when the candidates are worked out.

When one gate is not enough, draw the process. The BPMN document is the only source: the designer edits it, publishing
compiles it into an immutable version, and the engine runs that version. An instance keeps the version it started on.

```mermaid
flowchart LR
    subgraph Designer["bpmn-js designer (LiveView)"]
        XML["BPMN XML + ash: bindings"]
    end
    XML -- "publish: compile + verify" --> DEF["Definition row\n(immutable, versioned)"]
    DEF --> ENGINE["Token interpreter\n(Oban jobs)"]
    ENGINE --> TASKS["Human tasks + candidates\n+ timers"]
    ENGINE --> ACTIONS["Host actions\nvia ActionInvoker"]
    TASKS --> ENGINE
```

## When to use a process

Use one when you can draw the path before the work starts: an approval, a renewal, an offboarding. When you can state
only the goal, give an agent a mission instead. A process can start an agent's run as one of its steps, so you do not
have to choose once for the whole system.
[Automate the known path](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/09-automation-and-missions.md)
has the full argument.

## Installation

Needs Elixir 1.20 and PostgreSQL. Not yet on Hex. As a git dependency:

```elixir
defp deps do
  [
    {:ash_bpmn, github: "lukegalea/ash_bpmn"}
  ]
end
```

Then:

- instantiate the six core resources into one of your domains (the `ash_events`
  pattern — `use AshBpmn.Resources.Definition, domain: ..., repo: ...`), plus
  the optional ones for the features you use: `TimerJob` (the timer ledger),
  `Signal` (signal events), `Redrive` (retrying failed starts), and `Subscription`, `Cursor` and `Dispatch` (event
  triggers),
- point `config :ash_bpmn, assignment_resolver: ...` and `action_invoker: ...` at
  your two callback modules, and `decision_resolver: ...` at a third when a
  diagram has a business rule task (publishing refuses the diagram without it),
- add bpmn-js to your asset bundle and register the designer hook (one import),
  or register through `priv/js/hooks.js` instead — see
  [the designer](documentation/topics/the-designer.md#the-hooks-module),
- generate migrations.

`mix igniter.install ash_bpmn` does the formatter wiring; the guides below cover
the rest, step by step.

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_decisions` | Business rule tasks that evaluate a published DMN decision. | joined by the host, or by the other package | [code](lib/ash_bpmn/decision_resolver.ex) |
| `ash_judgments` | A service task that asks a typed question and routes on the answer. | joined by the host, or by the other package | [code](lib/ash_bpmn/runtime/interpreter.ex) |
| `ash_events` | Processes that start from something recorded in the audit log. | joined by the host, or by the other package | [code](lib/ash_bpmn/event_source.ex) |
| `ash_agent` | A process step that starts an agent run, waits, and routes on how it ended. | joined by the host, or by the other package | [code](lib/ash_bpmn/action_invoker.ex) |
| `ash_agent_tools` | Coding agents that read definitions, graphs and running instances. | development and tests | [code](lib/ash_bpmn/state_export.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`AshBpmn.Changes.RequireApproval`](lib/ash_bpmn/changes/require_approval.ex) | change: an approval on any action |
| [Process designer](lib/ash_bpmn/web/designer_live.ex) | LiveView over bpmn-js |
| [Instance viewer](lib/ash_bpmn/web/viewer_live.ex) | LiveView |
| [Definition, instance, token, human task and others](lib/ash_bpmn/resources.ex) | resources the host instantiates |
| [Assignment resolver, action invoker, decision resolver](lib/ash_bpmn/assignment_resolver.ex) | behaviours the host implements |
| [`mix igniter.install ash_bpmn`](lib/mix/tasks/ash_bpmn.install.ex) | installer: formatter wiring |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

- [Approve a waiting task](https://github.com/lukegalea/ash_enterprise/blob/main/docs/journeys/en/approve_a_waiting_task.md)

![The designer with a user task selected: its candidates, exclusions, outcomes and timers are in the side panel](documentation/assets/designer-user-task.png)

![The viewer on a running instance: the nodes holding tokens are marked, with the tasks and events behind them](documentation/assets/viewer-running.png)

A worked example that CI runs: [`test/ash_bpmn/approvals_test.exs`](test/ash_bpmn/approvals_test.exs).

<!-- package-card:journeys:end -->

Both screens are the demo application in [`dev/`](https://github.com/lukegalea/ash_bpmn/tree/main/dev), which you can run yourself.

## What it does not do

<!-- package-card:limits:start -->

- It runs a subset of BPMN. An element it does not support is refused at publish time, by id, and never ignored.
- It has no task inbox. Human tasks are rows on your resource, and you show them your way.
- It decides nothing. A gateway reads a value; an action, a table or a person produced it.
- The assignment resolver is the interface most likely to change before 1.0.
- The designer carries the bpmn.io watermark, which must stay visible in your application too.

<!-- package-card:limits:end -->

## Running the demo

`dev/` is a small Phoenix application that instantiates the six core resources,
implements the two callback modules against a hard-coded org chart, and mounts
the designer and viewer. It is the fastest way to see the whole thing
working, and it is where the screenshots above come from.

```bash
mix deps.get
mix dev.assets   # npm install + esbuild/tailwind into dev/priv/static
mix dev.setup    # create the database, migrate, seed a published process
mix dev.server   # http://localhost:4008
```

The seeds leave three instances behind — one waiting on a manager, one forked
into two parallel reviews, one already completed — so every view has something
real in it. `mix dev.reset` starts over. To regenerate the documentation
screenshots against a running server:

```bash
node dev/screenshots/capture.mjs
```

## Guides

- [How it works](documentation/topics/how-it-works.md): one document, compiled one way, a token per branch.
- [What it executes](documentation/topics/what-it-executes.md) and
  [what it refuses](documentation/topics/what-it-refuses.md).
- [The designer](documentation/topics/the-designer.md): embedding bpmn-js and the `ash:` extensions.
- [Running processes](documentation/topics/running-processes.md): workers, timers, joins and failures.
- [Assignment and maker-checker](documentation/topics/assignment-and-maker-checker.md): who may act, and showing people
  their tasks.
- [Authorization and tenancy](documentation/topics/authorization-and-tenancy.md): the engine's own authority.
- [The flight view](documentation/topics/flight-view.md): watching a process move.
- [Lessons 20 and 21 of the tutorial](https://github.com/lukegalea/ash_enterprise/blob/main/tutorial/20_approvals.livemd):
  approvals and processes in a running application.

## Contributing

Issues and PRs at [github.com/lukegalea/ash_bpmn](https://github.com/lukegalea/ash_bpmn).
`mix compile --warnings-as-errors` and the test suite must pass; CI runs both
against Postgres 16. Changes to the LiveViews or the designer hook should be
checked in the `dev/` app — the test suite exercises the LiveView contracts, but
only a browser exercises bpmn-js — and the affected screenshots regenerated.

Run `bin/install-hooks` once per clone. Git then runs `.githooks/pre-push` before every push: it
runs `scripts/pre-ci --only push`, the static checks CI runs (compile with warnings as errors in
test and dev, format, Credo, unused dependencies and the Iron Laws judge), inside the project's
devenv shell when devenv is installed. CI runs each static job from the same script, so the hook and
CI check the same list.

Agents: read [AGENTS.md](AGENTS.md) before you change this repository. It links the agent constitution (`AGENT_PRINCIPLES.md`).

## Licence

MIT. The embedded designer is [bpmn-js], which carries the bpmn.io licence: keep
the "Powered by bpmn.io" watermark visible and unmodified in rendered diagrams.
That obligation travels with your app, not with this package's MIT text — see
[the designer](documentation/topics/the-designer.md#the-watermark) before you
white-label.

[bpmn-js]: https://github.com/bpmn-io/bpmn-js
