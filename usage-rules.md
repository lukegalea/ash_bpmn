<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# ash_bpmn usage rules

_Rules for working with the ash_bpmn library, for humans and agents alike._

## The two layers

ash_bpmn ships an approval layer (`AshBpmn.Changes.RequireApproval`, human tasks,
candidates, timers) and a process layer (BPMN definitions, instances, tokens, the
interpreter). The approval layer stands alone — never require a process graph where
a single gate on an action will do. Most approval requests are single-gate
requests; reach for the designer only when routing, parallelism or joins exist.

## The architectural line

> **The process graph orchestrates. It never decides, never validates, and never
> authorizes.**

Every node resolves to a host callback (`AshBpmn.ActionInvoker` or a declared
callable for service tasks, your Ash actions for mutations). If a process definition contains a business
invariant, that invariant is now enforced in one place and bypassed by every other
caller. Business rules belong in Ash actions, changes and validations — never in
gateway conditions, never in resolver specs, never in the invoker.

## Rules

`mix ash_bpmn.install` adds `:ash_bpmn` to `import_deps` in your `.formatter.exs`, and nothing
else.

1. **Never `forbid_if` for maker-checker.** Segregation of duties is expressed as
   `excluding:` on the approval/task config, applied when candidates are resolved.
   The subtraction happens in data construction, not policy evaluation. The task
   records what was subtracted (`excluded_principal_ids`), so a candidate team the
   maker belongs to does not let them back in.
   A definition's and a subscription's publish refuse a `userTask` exclusion whose
   `subject.` field none of the process's subject resources has. Those are known only
   from the subscriptions that start it with the matched record as subject, so with
   none nothing is checked. A host action that restates either resource's `:publish`
   steps adds that resource's `SubjectFieldsExist` validation.
2. **Candidates are rows.** Human task candidate lists are materialized into
   `TaskCandidate` rows at task creation. Task lists are one indexed query joined
   on principal ids. Do not add per-row policy evaluation on top.
3. **BPMN XML is the single artifact.** There is no code DSL for processes and
   there will not be one. Do not generate XML from code, do not parse the graph
   back into domain structures, do not keep a second copy of the process anywhere.
   Edit in the designer (or in the XML), publish, done.
4. **Definitions are immutable and versioned.** `publish` is one-way. Instances pin
   their definition for life; never migrate in-flight instances automatically.
   A changed process is a new version (or a new key if token topology changes).
   The one deletion is `discard`, and it removes a draft only: published and
   retired rows are pinned by the instances that ran them.
   Which version a *new* instance runs, when the start names only a key, is yours to
   choose: implement `resolve/3` on your `AshBpmn.DefinitionLoader`
   (`config :ash_bpmn, definition_loader: ...`). It is asked by
   `start_instance(process: key)`, a process a subscription starts for an event, a call
   activity with no pinned version, and `restart_instance/2` with no target. Without it,
   or when it answers `:default`, the tenant's latest published version starts. So do not
   read `latest_published` to say what will start, and make `load/4` reach whatever
   `resolve/3` answers, or the instance stops at its first step.
5. **Tokens carry routing, not business data.** A token row holds node ids and
   status. Everything else is read from the subject through Ash at execution time.
6. **Timers must be cancellable.** Task completion cancels the task's outstanding
   timer jobs. If you add a new completion path, cancel the timers — an escalation
   email for a task approved four days ago is the canonical incident. When the host
   installs the timer ledger (`AshBpmn.Resources.TimerJob`), a new cancel path also
   records the cancellation on the ledger row with a reason
   (`record_cancelled`): Oban keeps no reason for a cancelled job and prunes the
   job itself, so the ledger row is the only answer to "why did this never fire?".
   To close a standalone task that no longer needs a decision, call
   `AshBpmn.withdraw_task/2` with a `reason:`, never the task's own `cancel` action.
7. **The interpreter reads the snapshot, never a module.** The engine loads
   `definition.graph`. Do not introduce compile-time module references into
   execution paths.
8. **Keep the bpmn.io watermark.** The embedded bpmn-js designer renders a
   "Powered by bpmn.io" logo. The bpmn.io licence requires it to stay visible and
   unmodified. Do not hide, move or restyle it.
9. **Conditions are FEEL, and there is only one expression language.** Gateway
   conditions are FEEL — the DMN expression language — validated at publish time and
   stored in the snapshot as **source text**, not as a parsed tree, so an in-flight
   instance keeps evaluating across engine upgrades. Equality is `=`, not `==`.
   A missing path under an ordering comparison is `null`, not `false`, and a gateway
   records it as a `:condition_null` event; a missing path under `=` is plain `false`
   and is *not* recorded — that asymmetry is FEEL to spec and is a real diagnostic gap
   worth knowing about. Go through `AshBpmn.Feel` and never call the engine directly,
   and in particular put every context value through `AshBpmn.Feel.to_feel_value/2`:
   FEEL numbers are decimal, so a plain Elixir integer in the context makes every
   numeric comparison a type error, which becomes `null`, which becomes a silently
   wrong branch. Evaluation is bounded: it runs in a task that is killed outright on
   timeout (a backtracking regex in `matches()` does not yield), and a timed-out
   condition is an error, never "branch not taken" — so a gateway whose condition
   cannot finish refuses to route rather than routing somewhere else.
   A `DateTime` in the context is a FEEL date and time with its offset, so it compares
   with and subtracts from `date and time("…")`, and `time(subject.ends_at)` has an
   offset too: compare it with `time("17:00:00Z")`. A date and time with an offset in a
   result is a `DateTime`. A `NaiveDateTime` is passed to the engine as it is. The engine
   has no leap second or offset over 14 hours: naming a field that holds one is
   `{:error, reason}`.
10. **A business rule task asks; it never decides.** `businessRuleTask` resolves to
    the host's `AshBpmn.DecisionResolver`, the third seam beside `ActionInvoker` and
    `AssignmentResolver`. The graph carries a decision *reference*, declared FEEL
    inputs, and the named scalar signals to promote onto the token -- and nothing
    else. Never put a rule table in the diagram: a rule in the graph is a rule every
    other caller bypasses, which is the defect the architectural line exists to
    prevent. The reference is verified at publish time, so a diagram cannot ship
    against a decision that does not exist.
11. **A gateway condition is FEEL, never a decision reference.** The composition is
    business rule task -> promote a signal -> gateway reads `routing.<name>`. A
    gateway that dereferenced a decision would do I/O inside a code path that is
    otherwise pure and in-process, and would put the decision back inside the graph.
    Past a parallel join the one token keeps each `routing.<name>` its branches agree
    on, or else the change of the one branch that changed it since the fork; failing
    both it is null, and the join's `:node_completed` event names the values under
    `"routing_conflicts"`. The step straight after a user task also reads
    `task.outcome`: the person's answer, or `"expired"`, so a flow on
    `task.outcome = null` does not catch an expiry.
12. **One binding vocabulary for every call a node makes.** Declared FEEL inputs
    (`ash:inputs`) and promoted signals (`ash:promote`) mean the same thing on a
    `businessRuleTask`, a `serviceTask` and a `sendTask`, and are extracted,
    validated and gated by the same code on all three: inputs are evaluated with
    FEEL against `subject`/`task`/`routing`/`assigns`, and only declared scalars
    reach the token. A `sendTask` is a `serviceTask` with a different icon --
    same config, same dispatch. Do not fork the shapes per node kind, and do not
    add a second way to hand a callee its arguments.
13. **The catalogue is the allowlist.** The designer's decision and action
    catalogues come from the host, as code (`AshBpmn.Catalogue.AshActions` is one
    way to build them). They make authoring honest -- a combobox of suggestions
    over the field, not a hand-typed guess --
    but they are not the runtime source of truth: the XML is, and invoking is
    still the only contract. When the host's `ActionInvoker` exports
    `exists?(ref) :: boolean`, the compiler verifies every service/send action at
    publish time, the same promise the decision resolver's `exists?/1` makes; a
    catalogue crash degrades the *panel* to free text, never the engine. A
    service or send task carries exactly one binding: `ash:taskConfig action=`,
    dispatched through the `ActionInvoker`, or `ash:call ref="Domain.name"`, a
    callable the host declared in a domain's `callables` block
    (`AshBpmn.Domain`). For `ash:call` the declaration is the allowlist: publish
    refuses a ref no configured domain declares and an `ash:input` that is not an
    argument of the callable's action.
14. **Actions are idempotent under redelivery.** Node execution may run twice
    (Oban redelivery, or a claim older than `config :ash_bpmn, claim_timeout:`
    taken back from a worker presumed dead). The token claim gate makes
    double-advance safe; it cannot un-run host work, so your `ActionInvoker`
    callbacks and callables must tolerate a second invocation. Key that on the
    invocation key, `{instance_id, token_id, node_id}`: `ctx[:invocation_key]`
    for the invoker, `context.ash_bpmn.invocation_key` for an `ash:call`
    callable. It is the same on every redelivery and new on the next execution
    of the node. Keep `claim_timeout` above your slowest service task.
15. **Engine calls go through `AshBpmn.Scope`, never `authorize?: false`.** Every
    internal call passes `AshBpmn.Scope.engine/2`, which carries the actor and the
    tenant and marks the call for the bypass each generated resource declares on
    `AshBpmn.Checks.AshBpmnInteraction`. There is exactly one exception —
    `AshBpmn.Scope.subject/2`, for reading the *host's* subject, which no ash_bpmn
    policy governs — and a test fails the build if a second one appears.
16. **Pass the tenant, and pass it explicitly.** `AshBpmn.start_instance/2` takes
    `:tenant`; operations on a record already loaded infer it from that record.
    Background jobs carry the tenant and the domain in their args, because a job
    outlives the process that enqueued it and has nothing else to read them from.
17. **A work item can sit on your base resource.** Every resource macro takes
    `:base` and `:base_opts`, so a human task inherits whatever your application
    arranged for every other record it owns. One ordering rule comes with it: a
    bypass in Ash short-circuits only the policies declared *after* it, and a base
    resource's policies are emitted first — so either put
    `AshBpmn.Checks.AshBpmnInteraction` at the top of the base's policy set or set
    `config :ash_bpmn, engine_actor:`. See `AshBpmn.Config.engine_actor/0`.

18. **Ask the export, not the tables, what is in flight.** `AshBpmn.StateExport.export/2`
    produces a stable JSON document of every live instance, its tokens, what each
    parked token is listening for, and a digest of the DSL element it is standing on.
    It is digest-only by construction: routing values and correlation keys are
    hashed, never emitted, so the document is safe to store, send and keep. The reads
    behind it are ordinary actions — `:in_flight` on the instance and token resources
    — so narrow it with arguments rather than by querying the tables.
19. **Classify before you migrate in-flight instances.** An instance pins its
    definition version for life, so publishing a new one changes nothing until
    somebody moves the running instances onto it.
    `AshBpmn.Migration.Classifier.classify/3` takes an export and the target
    definitions and answers, per instance, `safe_to_continue`, `needs_restart`,
    `needs_manual_attention` or `unknown` — the last with the reason attached. Treat
    `unknown` as work to do, not as a pass: it means the artefacts did not decide,
    and the two common causes (a target that was not supplied, a FEEL engine change
    under a conditional gateway) are both real.
20. **A restart supersedes; it does not resume.** `AshBpmn.restart_instance/2` is
    what a `needs_restart` verdict is for. The old instance moves to `:superseded` —
    its own status, not `:cancelled` — keeps its tokens and events, and gains
    `superseded_by_instance_id`; a new instance of the target starts at that
    definition's start node. **Nothing about how far the old run had got crosses**,
    and not for want of trying: carrying the tokens the classifier called safe would
    produce a marking the target can never reach by running, which is the process
    running twice in a sequential diagram and a starved join in a parallel one. What
    crosses is identity — subject, correlation id, accountability, the parent link,
    and `trigger_depth`, which is carried rather than reset because it is the bound
    that stops a subscription cycle. Everything abandoned is written into an
    `:instance_restarted` event on the successor and an `:instance_superseded` event
    on the predecessor, per token, including the parked waits that nothing will now
    wake and the call-activity children left with nobody to return to. Read that
    record; it is the only place those say anything.
21. **A signal resource must be audited, and its event must carry the tenant.**
    Signals are delivered through the host's event log, so the `Signal` resource
    only works on a base that writes to that log. Its nearest template,
    `ProcessEvent`, is deliberately `audit?: false`; copied wholesale, a `Signal`
    compiles, throws succeed, rows accumulate and nothing is ever delivered. Give
    it `audit?: true`, and make sure the event reaches the log carrying the tenant
    the way the log partitions by. Neither mistake raises. See
    `AshBpmn.Resources.Signal`.
22. **Triggers and signals need an `AshBpmn.EventSource`.** Set
    `config :ash_bpmn, event_source: MyApp.Audit.EventSource`, a module implementing
    the `AshBpmn.EventSource` behaviour — the adapter that streams the host's event
    log to the engine's sweep. It is the only coupling to that log; the engine never
    sees the log's own types. The trigger sweep raises at start without one, so
    subscriptions and signal delivery do not run on a host that has not set it.
    A signal does not start a process: publishing a `kind: :signal` subscription is
    refused. A signal wakes a running instance parked at a signal catch event; to
    start one, subscribe with `kind: :message` to the record the signal is about.
23. **A parked token is `:waiting`, not stuck.** A token at a catch node (timer,
    message, signal, call-activity return) has no job queued and may sit that way
    for months; that is a correct steady state. Leave its status to the engine:
    only the wake that claims it out of `:waiting` (`:claim_waiting`, a
    compare-and-set) may move it, which is what makes delivery redelivery-safe and
    lets the first of a racing timer, boundary or cancel win. The recovery sweep
    (`AshBpmn.Runtime.SweepWorker`, safe on a cron) hands on an `:active` or stale
    `:executing` token only when no live job carries it, and never touches
    `:waiting` ones; a wait whose waker is gone is reported, not repaired. Do not
    count `:waiting` tokens as stuck work.
24. **Retry is for `:failed`; restart is for a new definition.**
    `AshBpmn.retry_instance/2` resumes a `:failed` instance and re-enqueues the
    tokens the engine gave up on, each with a fresh attempt budget — so fix the
    cause first, or the retry spends that budget on the same failure. A step after a
    human task keeps the person's decision. Use the non-bang form where a person
    presses the button, and show the message: the retry is refused, with nothing
    changed, when that decision is no longer on record (a token made by an earlier
    version, its first job pruned) or somebody has retried the instance already. It
    refuses an `:errored` instance: an error end event is a designed outcome, and its dead
    tokens are branches killed on purpose — start a new instance instead. Moving a
    run onto another definition is `restart_instance/2` (rule 20), not a retry.
25. **Live token movement needs a `:pubsub_server`.** `AshBpmn.FlightView`
    broadcasts every token transition on Phoenix PubSub after it commits, but only
    when `config :ash_bpmn, pubsub_server:` names a running PubSub. Without one the
    broadcasts are silent no-ops and `subscribe/2` returns
    `{:error, :pubsub_not_configured}` (or `:pubsub_not_running`); poll
    `token_positions/2` instead. Even with it, a broadcast is a hint — views that
    must be exact re-fetch `token_positions/2`. See
    [the flight view](documentation/topics/flight-view.md).
26. **Present tasks from your own `HumanTask`, as the person.** ash_bpmn ships no
    task list screen and does not depend on a UI library. Read the generated
    `:awaiting_actor` action as the person for the board's lanes (open tasks they
    or one of their teams are a candidate for, claimed tasks they hold; nothing
    when nobody is acting; `Ash.count/2`, `Ash.aggregate/3` and counted pages on
    an `:awaiting_actor` query count the same tasks, but a relationship aggregate
    naming it as `read_action` does not narrow), and
    make claim, complete and delegate actions on your `HumanTask` that call
    `AshBpmn.claim_task/2`, `complete_task/2` and
    `delegate_task/2` with the person as `actor:`, never a service account. Those
    functions check who acts: claim and an open-task completion need a candidate,
    a claimed-task completion and a delegation need the holder, a delegate must be
    a candidate, and a task's recorded exclusions refuse the maker even through a
    candidate team. The claim's UPDATE matches only an `:open` row, so a concurrent
    claim loses. Never authorize people on `HumanTask`'s own `:claim`, `:complete`
    or `:delegate`: they check nobody, and refuse any caller but the engine.
    `:force_complete` checks nobody either; authorize it for administrators only.
    If a role or an assignment can end while a task waits, implement the resolver's
    optional `still_candidate/2`: it is asked at each act (claim, complete, and both
    people of a delegation), in the act's transaction, and only `:ok` passes. Put a
    `:basis` map on every principal you resolve, and on every `TaskCandidate` row you
    write by hand, so it knows what to check; any one that still holds is enough. Read
    the rows you check `FOR SHARE`, after your `:host_lock` if you have one, and keep
    the callback quick: it runs under both locks. Decide what a row with a nil `basis`
    (written before you gave one) means, and read `%{}` the same way. An act returns
    `AshBpmn.CandidateUnchecked` when the callback failed: that is "try again", not a
    refusal. A claimed task whose holder is refused is freed
    with `AshBpmn.release_task/2` and a `reason:`, which checks nobody: call it
    from an action only those who may reassign work can run. See
    [asking again at each act](documentation/topics/assignment-and-maker-checker.md#asking-again-at-each-act).
    For team candidates, implement the resolver's optional
    `team_ids/2` (or put `:team_ids` on the actor). The candidacy read calls
    `team_ids/2` several times per read or count, so keep it cheap. See
    [presenting tasks to people](documentation/topics/assignment-and-maker-checker.md#presenting-tasks-to-people).
27. **Name a business error; never dress a fault as one.** An error boundary
    catches only a typed business error: `{:error, {:bpmn_error, code, details}}`
    from an `ActionInvoker`, an `AshBpmn.BpmnError` from an `ash:call`
    callable, an error end event in a called child. `code` is matched on the
    `errorCode` of the `bpmn:error` the boundary references. Throw one for an
    answer ("coverage denied"), never for a fault ("the insurer timed out"): a
    business error is not retried, and one nothing catches fails the instance
    at once (`:action_failed`, reason `"unhandled_error"`). Error boundaries
    attach to service, send and call activity nodes, always interrupt, and name
    an `errorRef` whose `bpmn:error` has an `errorCode`.
28. **Cancel the top of a call tree, as the person, with a reason.**
    `AshBpmn.cancel_instance/2` cancels the instance and every running instance its
    call activities started, in one step, and each `:instance_cancelled` event
    records `"cancelled_by_id"` and `"reason"`. Pass `actor:` and `reason:`, and do
    not cancel the children yourself first.
29. **Stamp the trigger depth on what a process writes.** The correlator starts
    each instance with the hop it is (`trigger_depth`) and refuses past
    `trigger_max_depth`, but it reads an event's depth from the event's
    `metadata.trigger_depth`, which only the host can write. The engine hands the
    instance's depth to every step: `ctx[:trigger_depth]` for the invoker,
    `context.ash_bpmn.trigger_depth` for an `ash:call` callable. Put it into the
    audit metadata of the rows those writes produce, the way you put the
    correlation id there. Without it a process that writes the resource its own
    subscription watches restarts itself once per sweep, with no bound.
30. **A failed dispatch is a row you can drive again.** When the funnel raises,
    the sweep writes a `:failed` row (`:funnel_error`, message in `error`) before
    its cursor passes the event. Failed rows do not hold the
    `(subscription_id, event_id)` identity, so
    `AshBpmn.Triggers.Correlator.dispatch_event/4` with `redrive: true` can run
    the event again, and at most one start per event still holds. A `:no_definition` row
    means nothing is published under the key, or, with text in `error`, that your
    definition loader refused or raised; no version was pinned, so a re-drive runs the one
    the loader answers then. Publishing a
    subscription's next version retires the previous one in the same transaction
    and stamps the event boundary between them (`effective_sequence`,
    `retired_sequence`); each event belongs to one version. Run
    `mix ash.codegen` after upgrading: the dispatch index and both columns change.
31. **The generated bypass covers the generated actions.** Each macro's bypass
    names the actions that macro generates
    (`AshBpmn.Checks.AshBpmnInteraction.engine_actions/1`). An action you add to a
    generated resource is yours to authorize: the engine's mark does not reach
    it. Keep that in mind before calling a host action with `AshBpmn.Scope.engine/2`.
32. **Metrics come from the package's events.** Declare sweep lag over
    `[:ash_bpmn, :triggers, :sweep]` (`lag`) and event-to-start latency over
    `[:ash_bpmn, :triggers, :dispatch, :start]` (`latency`, native units).
    `lag` is only there when your adapter implements
    `AshBpmn.EventSource.latest_sequence/1`; implement it with one indexed read.
    See `AshBpmn.Triggers.Telemetry`.
33. **Re-drive through a `Redrive` resource, as a person.** Instantiate
    `AshBpmn.Resources.Redrive` in the BPMN domain, beside `Dispatch` and
    `Subscription`, and call its `:redrive_failed` (a range of the log) or
    `:record` (one failed dispatch) with the operator as `actor:`. It generates no
    engine bypass and no policies: write the policy that says who may re-drive,
    because a re-drive starts processes. Pass `authority:` when a version runs on
    an authority that can lapse, so it is checked at the re-drive and not borrowed
    from the moment the event happened. Implement `AshBpmn.EventSource.event/2`
    with one indexed read. Prefer this to calling
    `Correlator.dispatch_event/4` with `redrive: true` yourself.
34. **Compute a deadline from the case, in the diagram.** A timer's moment may be
    an expression (`date="= subject.notice_at"`, `duration="= ..."`, a `timeDate`
    or `timeDuration` beginning `=`). It is evaluated once, when the timer is
    armed, and recorded as an instant; declare every calculation, aggregate and
    related path it reads in the node's `ash:load` (an attribute is always there). Missing data is a timer incident (`:timer_unresolved`, the
    instance failed at the node), never a default: write the fallback into the
    expression. A literal date is refused. Deduplicate notices on the firing's
    `key`, never on the event id: delivery is at least once. `until="claimed"`
    for "nobody picked it up", the default for "nobody finished it".
35. **Call `reschedule_timers/2` from the change that moves a date.** An armed
    timer's instant is a fact and does not follow the data. When a host changes a
    field a timer expression reads, it calls `AshBpmn.reschedule_timers(subject)`
    in the same transaction and fails the change on `{:error, _}`. Repeat with a
    bounded `cycle` on a reminder or a non-interrupting boundary, never with a
    host-side loop of reminders; an unbounded clock belongs in the host's
    scheduler.
36. **A notifier says what happened to each recipient.** `deliver/2` answers
    `:ok` only when every recipient was handed the notice. A recipient the host
    will not try again (suppressed, rejected, no address, an ambiguous send) goes
    in `{:ok, %{not_reached: [{principal, reason}]}}`; when nobody was reached and
    nobody will be retried, answer `{:error, {:final, reason}}`. Answer
    `{:error, reason}` only for what a retry can fix. Tell every recipient you
    can before answering: one failed address must not silence the rest. On a
    claimed task `notice.holder` holds it, and the people an escalation added can
    act only if the holder delegates: write that, not "the task is yours". An
    escalated person's claim or decision carries `"authority" => "escalation"`;
    show it wherever the decision is shown as evidence.
37. **Start real work as `:live`; nothing else has effects.** Pass
    `execution_context: :live` to `start_instance/2` wherever real work starts,
    and to `decide/2` for a standalone approval that fires an action; stamp
    `"execution_context" => "live"` in the metadata of writes a subscription may
    start a process from, beside the correlation id and the trigger depth. A
    service or send task (either binding) reaches its callee only in `:live`, and
    the callee sees `ctx[:execution_context]` or
    `context.ash_bpmn.execution_context`. In `:scenario`, `:eval` or `:shadow` a
    task answers from its `<ash:stub>` (`<ash:output name from/>`, FEEL, promoted
    like a real result, recorded `:action_simulated`), or is refused. A context
    that is missing, unknown or unreadable is refused too, never assumed live:
    the instance fails at the task with `:effect_refused` and is not retried.
    Children, restarts and signals carry their instance's context; never pass a
    child one of its own.

38. **A recurring process says what it recurs for, in the diagram.** A process
    started on a schedule opens a new instance, and its tasks, every run. Declare
    `<ash:recurrence key="subject.owner_id" mode="supersede"/>` in the process's
    `extensionElements` and a new run supersedes the earlier run still open for
    the same process key, tenant, execution context and key value: it becomes
    `:superseded`, its open tasks are cancelled with `:task_cancelled` events naming the new run, and the
    new run's `:instance_started` event lists what it replaced. Key on what one
    recurring thing is (an owner, an account), never on something every run has
    afresh: a key every run has its own value for supersedes nothing. A run with a
    claimed task is left running and named in the new run's event. A key that is
    null refuses the start. Do not declare it on a process whose runs are each a
    separate question.

39. **A sequence with people, waits or decisions is a process, started by
    `AshBpmn.Changes.StartProcess` on the action that owns it.** The change runs after
    the record is written, in the action's transaction, so the record and its process
    commit together, and an unpublished key fails the action with a message naming it.
    Do not hand-roll `start_instance` in an `after_action`.

        create :open do
          accept [:name, :case_number]

          change {AshBpmn.Changes.StartProcess,
                  process: "case.review",
                  correlation: :case_number,
                  execution_context: :live}
        end

    `execution_context:` is required and explicit; an `:execution_context` in the
    action's context wins, so a scenario or an evaluation that calls the action never
    starts live work (rule 37). Read an action's context with
    `AshBpmn.ExecutionContext.from_context/1`, which answers `{:error, :missing}` or
    `{:error, :unknown}` rather than a guess; never treat either as `:live`. When the
    start needs more than the four options (a guard on whether the row was inserted, a
    different actor), write it in the host with `AshBpmn.start_instance/2`.
40. **A BPMN signal event is not an Ash signal.** A signal throw or catch event
    (`AshBpmn.Resources.Signal`) is a node in a process: it is stored, delivered to the
    tokens waiting on it, and replayable from the log. An Ash signal
    (`Ash.Signals`, a module ending `.Signals`) is an in-process notification between
    resources, with no buffer. An Ash signal never wakes a parked token: an event that
    arrives before the token reaches its wait would be lost. To wake a process from
    another domain's fact, throw a BPMN signal or message, or let a subscription start
    it from the log (rules 21 and 22). To start a process because an action happened,
    use `StartProcess` on that action.

    Two more things carry the word, and neither is a BPMN signal event. A host may
    keep a domain record of its own that it calls a signal: to this package it is
    plain data, and it starts or wakes nothing. And the *promoted signals* of rules
    10 to 12 (`ash:promote`, `ash:signal`) are named scalars lifted onto a token's
    routing variables: nothing is thrown or delivered. So "signal" means one of four
    things (a BPMN signal event, an Ash signal, a host's domain record, a promoted
    token variable); say which.
41. **A host whose writes take a lock of their own names it: `host_lock:`.** An audit log
    written in order takes the tenant's lock before each row. The engine locks an instance
    before it writes it, so without the setting two transactions can hold what the other
    wants (`40P01`). `config :ash_bpmn, host_lock: {MyApp.Audit, :lock!, []}` has the engine
    take that lock first; it is called with the tenant, and must take the lock the host's
    writes take, until the transaction ends. Inside the engine, a row or advisory lock is
    taken in a `Step.transaction/3` given `lock:`, or after `AshBpmn.LockOrder.host_lock!/1`.
42. **Multi-instance is parallel only, and what follows it runs once.** A service,
    send, business rule or user task, or a call activity, holding
    `<bpmn2:multiInstanceLoopCharacteristics isSequential="false">` with
    `<ash:collection from="subject.property_ids" as="property_id"/>` inside it runs
    once per element, each on its own token with the element in `routing.<as>`. The
    collection is a list of scalars (ids, not records): an empty one carries straight
    on, a null one is a failure. The flow after the activity is taken once, after the
    last element; neither `routing.<as>` nor a value an element promotes
    (`ash:promote`) goes with it. After a user task, `task.outcome` is the outcome
    every element shares (an expired one counts as `"expired"`), and null when they
    differ, so give the flow or gateway that reads it a default. With no flow to
    take, the last completion is refused if the elements agree, and the instance
    fails at the task (`"no_flow_selected"`) if they differ or the last one expired.
    A call activity's child gets the parent's subject and is not told its element.
    Boundary events on a multi-instance activity are refused: put an `ash:timer` on
    the user task, or draw the deadline inside the called process.
43. **Check a diagram's token flow before publishing it; `publish` does not.**
    `mix ash_bpmn.check FILE.bpmn [--max-states N] [--invariants deadlock,reachability]`
    compiles the diagram and explores how tokens can move along its flows.
    `deadlock` is tokens left with nothing able to fire; `reachability` is a
    `userTask` that never fires. Omit `--invariants` for both. It prints JSON:
    `verdict`, `violations` (each with `invariant`, `witness` node ids and `detail`)
    and `stats`. `"proved"` means the invariants asked for held over that whole model;
    `"bounded"` means `--max-states` (default 10,000) stopped the search and proves
    nothing.
    **Gate on `verdict` being `"proved"`, not on the exit code:** 1 is `"violated"`
    and 2 is a usage error or a document that does not compile (errors on stderr, no
    JSON), but `"bounded"` exits 0. In code, `AshBpmn.Check.check/2` takes XML
    or a compiled graph (a definition's `graph`), with `:invariants` and
    `:max_states`; XML that does not compile is `:unknown`, and an invariant that does
    not exist raises. The task does not start your application, so check a
    diagram whose compile asks the running host (a decision resolver's `exists?/1`)
    in code.

    The model is not the engine:

    - conditions are not evaluated, so every branch of an exclusive gateway is
      possible;
    - a parallel join is strict, where the engine stops waiting for a branch that can
      no longer come, so an exclusive choice feeding a join is reported as a
      `deadlock` the engine would pass;
    - a boundary event can fire whenever its activity holds a token; a
      non-interrupting one fires once per token, also when its timer repeats, and a
      path from one back to its own activity has no end, so the verdict is `bounded`;
    - so a boundary that leads a branch away from a parallel join is reported as a
      `deadlock` too, as an exclusive choice is;
    - an end event, even a terminate or error end, takes only its own token;
    - the search stops at the first deadlock, so a diagram that has one is `:unknown`
      to a check of `reachability` alone.

## Testing

- Engine tests run against real Postgres with the Oban shim in `:inline` mode
  (`config :ash_bpmn, oban_testing: :inline`): advance jobs execute synchronously;
  timers are stored, never fire themselves — fire them explicitly with
  `AshBpmn.Runtime.Oban.TestJobs.fire!/2`.
- An inline job a step enqueues runs when the outermost step commits, as a real
  job runs after its insert commits. The trigger sweep and the re-drive action make
  their own transaction the outermost step, so a triggered instance's first step
  reads its committed dispatch, and a failure in that step raises from the sweep
  rather than being recorded as a failed start. If you open a transaction around
  engine calls yourself and a step must see what you write after them, wrap it in
  `AshBpmn.Runtime.Step.boundary/1`.
- Approve the negative paths: expiry, cancellation, lost claim races, join
  starvation, instance failure after max attempts. A process suite that only tests
  the happy path is testing a distributed system for the absence of its defining
  property.
- To change an `:ash_bpmn` setting (`:oban_testing`, `:event_source`,
  `:decision_resolver`, …) for one test, set
  `config :scoped_env, process_overrides?: true` in `config/test.exs`, call
  `ScopedEnv.Test.start!()` in `test_helper.exs`, and use
  `ScopedEnv.Test.put_env(:ash_bpmn, key, value)` rather than
  `Application.put_env/3`. It holds for the test's own process tree, so the test can
  run async.

## The iron laws and the judge

Agent work here is also governed by the **26 Iron Laws** — adapted from the
phxagents project (phxagents.dev/iron-laws, MIT), codified in the
`ash_agent_tools` package with a deterministic judge (`mix ash_agent.laws`).
This package adds **no dependency** for that: run the judge from any checkout
that has it, or judge a snippet in-VM with `AshAgentTools.judge_laws/1`.

    mix ash_agent.laws                            # the law registry as JSON
    mix ash_agent.laws FILE [FILE...]             # judge files
    mix ash_agent.laws --code 'SNIPPET'           # judge a snippet
    git diff main | mix ash_agent.laws - --diff   # judge only added lines

The laws with the most teeth *for this codebase*:

- **#7 — jobs are idempotent.** The engine's workers run at-least-once
  (`advance` stops at the engine's `config :ash_bpmn, max_attempts:`, default
  five, or at its Oban job's ten, whichever runs out first; the timers allow
  three). Double-advance is
  made safe by the token claim gate (rule 14), not by job uniqueness — the
  workers that carry a token or a timer deliberately declare no `unique:` because
  a uniqueness window would suppress a legitimate redelivery. The sweeps carry
  nothing and do: the recovery sweep on the worker, the trigger sweeps at the
  insert site. Do not "fix" the missing `unique:` on the others. And remember the inline test shim reads `unique:` differently
  from production (`AshBpmn.Runtime.Oban`).
- **#8 — Oban args are string-keyed.** Job args serialize through JSON, so a
  worker reads `args["instance_id"]`, `args["tenant"]`, `args["kind"]`. An
  atom-keyed read matches nothing and fails silently, and the failure is a
  parked token, not an error. This is also why a timer kind arriving from args
  is mapped explicitly rather than through `String.to_existing_atom/1`.
- **#9 — store IDs, not structs.** Job args carry `instance_id` and
  `token_id`; the worker re-reads the rows through Ash under
  `AshBpmn.Scope.from_job/2`. Freezing state at enqueue time is wrong here by
  more than the usual staleness: between enqueue and run the instance may have
  been superseded (rule 20), and the only honest move is to read it fresh and
  fail the claim.
- **#10 — no `String.to_atom` on anything a diagram or a form can produce.**
  This is a scar, not a style preference: the bespoke expression engine this
  package deleted called `String.to_atom/1` on FEEL path segments from
  tenant-authored XML, and task outcomes were stored as atoms until a
  completed task could not be read back — which is why they are strings now.
  Runtime names resolve through `String.to_existing_atom/1` (subject,
  subscription, interpreter, domain resolver) or fixed allow-lists. A new
  conversion of a diagram- or form-derived string to a fresh atom is a bug.
- **#20 — wrap third-party surfaces once.** FEEL goes through `AshBpmn.Feel`
  and nowhere else (rule 9); the bpmn-js designer is embedded in one module;
  Oban is reached through `AshBpmn.Runtime.Oban` so the inline test shim and
  production share one seam. A second call site is where the decimal-number
  rule and the watermark get forgotten.
- **#22 — verify before claiming done.** Compile, run the suite against real
  Postgres with the inline Oban shim, and show the output — on the negative
  paths, per Testing above: expiry, cancellation, lost claim races, join
  starvation.
