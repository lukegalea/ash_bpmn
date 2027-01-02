<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Change Log

All notable changes to this project will be documented in this file.
See [Conventional Commits](https://conventionalcommits.org) for commit guidelines.

<!-- changelog -->

## [Unreleased]

- A host may be asked again, at each act on a task, whether the person still qualifies. `AshBpmn.AssignmentResolver` has an optional `still_candidate/2`, asked at a claim, a completion or decision, and about both people of a delegation, in the act's transaction and after the engine's locks. It is given the context `candidates/2` got, read again, and the step's clauses. Only `:ok` passes. `{:error, reason}` refuses the act with an `ArgumentError` that says why. A callback that fails is not a refusal: the act returns the new `AshBpmn.CandidateUnchecked`, which says to try again and carries the error. A resolver without the callback is not asked.
- A principal a resolver answers may carry `:basis`, a map saying what made them a candidate. It is kept on the candidate row and handed back to `still_candidate/2`. The `TaskCandidate` macro gains a nullable `basis` attribute, which every read of the rows selects. **A host runs `mix ash.codegen` and migrates before it runs this version.** Rows written before have no basis, and nothing fills it in. A principal named by several clauses is written as one row that keeps the basis of each; it used to fail the step on the unique index. An escalation that names somebody who is a candidate already adds its basis to their row, through a `TaskCandidate` `:add_basis` action only the engine can run, and its event lists them under `basis_added`. **A host that lists the engine's actions itself adds it.** A basis that is not a map is an undeclared answer.
- Add `AshBpmn.still_candidate/3`, which asks whether a person is a candidate for a task who still qualifies, without acting on it. It does not check who is asking.
- A principal a resolver answers names its type as an atom, `:user` or `:team`, as the contract says. One that answered it as a string was accepted, and **is now refused as an undeclared shape when the task is created**.
- Add `AshBpmn.release_task/2`, which opens a claimed task again without its holder and records who released it and why in a `:task_released` event. It needs a `:reason` that is not blank. It does not check who may release: call it from an action that does. The `HumanTask` macro gains a `:release` action only the engine can run. **A host that lists the engine's actions or the event kinds itself adds both.**

- Publishing a `kind: :signal` subscription is refused. It could be published, but the trigger sweep reads `:message` subscriptions only, so it never started a process and left no dispatch row to say so. A subscription published before this is left as it is, and still starts nothing. A signal catch event in a running process is unaffected. **A host action that restates `Subscription`'s `:publish` steps adds the `AshBpmn.Resources.Subscription.KindSwept` validation.**
- `AshBpmn.Check` and `mix ash_bpmn.check` follow boundary events. A user task behind one was reported as never fired, and a deadlock that only a boundary leads to was not found. **A diagram with boundary events can change its verdict**: one whose boundary leads a branch away from a parallel join is now `:violated` with a `deadlock`, as an exclusive choice there already is, although the engine would pass the join.
- A `DateTime` from the subject, routing or an event is a FEEL date and time with the same offset. Subtracting a `date and time(…)` literal from it was null, so a timer written that way failed its instance, and so were `=`, `<`, `now() - subject.at` and `subject.at.year`. **A running process can take another way than it took before**: a condition that was null or false for these now has an answer, and `time(subject.at)` now has an offset, so a comparison with a time that has none, such as `time("17:00:00")`, is null: write `time("17:00:00Z")`. A date and time with an offset that an expression returns is a `DateTime`, also one written as a literal. Unless it is a value that went in unchanged it is in UTC, so a literal with a zone or an offset can come back on another calendar day: `date and time("2026-01-02T00:00:00@Europe/Paris")` is `2026-01-01T23:00:00Z`. A `DateTime` with a leap second or an offset over 14 hours, which FEEL cannot represent, is `{:error, reason}` from `AshBpmn.Feel.evaluate/3` when the expression names its field, and does not matter to one that does not.
- **A process an event starts runs the definition the host's loader chooses.** The trigger funnel started the tenant's latest published version of the key and never asked `AshBpmn.DefinitionLoader.resolve/3`, which `AshBpmn.start_instance/2` by key and a call activity's child do. So a host that lets a tenant hold an older version, or run a baseline kept in another tenant, started something else for an event. **A host whose `:definition_loader` implements `resolve/3` has to act before it upgrades**: from then on its event starts, a decision route's included, run what `resolve/3` answers. A tenant that published its own version and recorded no choice moves to whatever the loader answers without one, and a subscription that recorded `:no_definition` because the tenant published nothing starts to start processes when the loader answers a baseline. Record a choice for each tenant that must stay on what it runs, and look for code that reads `latest_published` to say what an event will start. Nothing changes for a host with no loader, a loader without `resolve/3`, or one that answers `:default`. A loader that refuses or raises starts nothing: the dispatch is `:failed` with reason `:no_definition` and the text in `error`, and the event's other subscriptions go on. A database error inside the loader is different: it aborts the event's transaction, so every subscription of the event is recorded `:funnel_error` and can be re-driven, and an instance waiting for the event is not woken. An event that has started keeps its version when it is replayed or re-driven.
- `AshBpmn.restart_instance/2` with no target asks `resolve/3` as well, where it took the tenant's latest published version. **The same hosts are affected.** `:definition`, `:definition_id` and `:to_version` are unchanged. An instance that runs a definition outside its own tenant can be restarted without naming a target; that raised.
- `mix ash_bpmn.check` exits 2 for a document that does not compile, as it says; it exited 0, so a CI step on the exit code passed one. An invariant that does not exist is refused by the task and raises in `AshBpmn.Check.check/2`, where it was `:proved`. Checking `:reachability` alone on a graph that deadlocks is `:unknown`, where tasks past the deadlock were reported unreachable.
- `usage-rules.md` covers `mix ash_bpmn.check` and what its model leaves out, multi-instance activities, what a gateway reads after a join or an expiry, the publish-time check of exclusion fields, and per-test configuration.
- Configuration is read through `ScopedEnv.get_env/3` ([scoped_env](https://github.com/lukegalea/scoped_env)), which is `Application.get_env/3` outside a test build. A host whose test build sets `config :scoped_env, process_overrides?: true` can change an `:ash_bpmn` setting, such as `:oban_testing`, `:event_source` or `:decision_resolver`, for one test with `ScopedEnv.Test.put_env(:ash_bpmn, key, value)`, so that test can run async. `:ash_domains` falls back to `:ash`'s own key the same way.
- What follows a multi-instance user task or call activity runs once, after its last element, as it already did for a service, send or business rule task. Each element that ended used to go on by itself, so the rest of the process ran once per element, each time with one element's outcome. **A running process changes at the upgrade**: elements that had already gone on are left alone, and the ones still open now wait for each other and go on once. After a multi-instance user task `task.outcome` is the outcome every element shares, an element that expired counting as `"expired"`, and null when they differ; a gateway there should have a default flow. The element's own key is no longer in `routing` past the activity. See "Multi-instance activities" in `documentation/topics/running-processes.md`.
- Refuse a timer boundary event on a multi-instance user task or call activity, as an error boundary there already was. It compiled and its timer was never armed. A published definition that has one keeps running as it did.
- A gateway after a task that expired reads `task.outcome = "expired"`, as it reads a person's answer. It read null, and `"expired"` only counted on the task's own outgoing flows. The step straight after the task, whatever its type, reads the same, and so does one that a retry or the recovery sweep runs again. **A running process can take another flow after an expiry than it took before**: a flow on `task.outcome = "expired"` is taken where the default was, and a flow on `task.outcome = null` no longer is. A token already past that step is left where it is.
- Values promoted before or on the branches of a parallel fork are kept past the join. The token past it carried no `routing`, so everything after it read null, also a value promoted before the fork. Each name now keeps the value the branches agree on, or the one that a single branch changed since the fork. Where they differ and more than one changed it, it is null, and the join's `:node_completed` event names the values under `"routing_conflicts"`. **A running process can go another way after a join than it would have before**: a step that reads `routing.<name>` there gets the value where it got null. Branches that are already waiting at a join are covered. A token already past one is not repaired. See "What the token past a join carries" in the running processes topic.
- A definition's or a subscription's publish is refused when its process has an exclusion naming a `subject.` field that none of the process's known subject resources has. The error names the task, the clause, the field and the resources. The subject resources are known where a process meets a subject: a subscription whose subject is the record it matched (`subject_of` is `event.record_id`, the default) and the other draft or published subscriptions that start the same process, and, for a definition, the subscriptions that start it. One process may serve several kinds of subject and list the fields of each, so a field only some of them lack is accepted. `AshBpmn.Compiler.SubjectFields` does the check: `unknown_fields/2` for a graph and a list of resources, and `warnings/2` for one resource. **A host action that restates `Subscription`'s `:publish` steps adds the `AshBpmn.Resources.Subscription.SubjectFieldsExist` validation.**
- A subject that cannot be read is no longer taken for no subject. `AshBpmn.Subject.load/3` answered `nil` for a read that failed, and the process went on. It now raises `AshBpmn.SubjectUnreadable`, and still answers `nil` for a process about nothing and for a record that is not there. A step is tried again, and after its last attempt the instance fails at the node with the error on its `:action_failed` event; `AshBpmn.retry_instance/2` asks again. Completing or deciding a task, starting a recurring process and `reschedule_timers/2` answer `{:error, %AshBpmn.SubjectUnreadable{}}` and change nothing. An expiry and an escalation are retried and recorded. A conditional catch stays parked, with a `:condition_null` event. **A process whose subject can never be read now fails at its next step, where it used to run on without one**: one whose `subject_type` names a module that was renamed or removed or is not an Ash resource, one started with a `subject_type` that is not `to_string(module)` (a label, or the name without `Elixir.`), or one whose resource has no `:read` action. See "When the subject cannot be read" in the running processes topic.
- An `ash:load` path the resource cannot load costs only that path. One that named an existing word, an ordinary attribute included, lost the node its whole subject. **A node that declares one reads its subject from now on.**
- `AshBpmn.decide/2` reads the subject in the same transaction as the decision, before it commits, so a decision is not recorded when the action it fires could not be handed its subject.
- Add `AshBpmn.withdraw_task/2`, which cancels a standalone task that no longer needs a decision, with its timers, and records why. A host whose request was settled another way had only the resource's own `cancel`, which leaves the timers running and nothing on record. Additive.
- A task that expires with no outgoing flow for it fails its instance, with an `:action_failed` event whose reason is `"no_flow_selected"`. It left the token `:executing` and the instance `:running` with nothing on record, and the recovery sweep later ran the node again and opened a second task. `AshBpmn.retry_instance/2` asks again.
- Cancelling, restarting or superseding an instance while a worker claims one of its tokens succeeds. A claim holds only the token's own row, so it could land between the read of the live tokens and the write that ends them; on a host whose token resource carries an optimistic lock the write was then refused as stale (`Ash.Error.Changes.StaleRecord`) and nothing was stopped. The tokens are now locked as they are read, after the instance. An end event that stops the other branches does the same, where it used to fail and be retried.
- A task that expires keeps the values promoted before it. The token past an expired task carried no `routing`, so a later gateway, candidate or exclusion that reads `routing.<name>` found null, where after a completed task it found the value. **A running process can take a different flow after an expiry than it took before**: the one its conditions name. A token that passed an expired task before the upgrade is not repaired.
- An expiry that cannot be routed says so. When a condition on the task's own flows could not be evaluated, the timer's job was retried twice and discarded: the task stayed open past its deadline with no timer left to end it, and nothing was on record. The attempts before the last still change nothing and ask again. After the last one the expiry stands and the instance fails at the task, with an `:action_failed` event that carries the error, the attempts and the timer's key. `AshBpmn.retry_instance/2` asks again. A task whose timer was already discarded is not repaired.
- The recovery sweep (`AshBpmn.Runtime.SweepWorker`) can be put on a cron. It hands on a step only when no live advance job exists for the token, after a minute's grace for one just made active, and asks again about the token and the job under the instance's lock. A step that is queued, running, snoozed or waiting for a retry is left alone, where each sweep used to enqueue another job for it and spend its attempts early. The same holds for a claim older than `claim_timeout`: while its job is live the job takes the claim back itself, and an `executing` job counts as live for an hour (or `claim_timeout`, if longer), so a worker that died is now recovered when Oban's `Lifeline` has put its job back or, without `Lifeline`, after the hour. `:sweep_recovered` for an `:active` token now says `"problem" => "lost_job"`.
- `AshBpmn.retry_instance/2` keeps what a person decided. It gave a step after a human task a job without the task's outcome, so the gateway there took its default flow whatever the decision was. **A retry can now be refused where it used to go through**: when nothing on record says what was decided before a step it would retry, it answers `{:error, message}` naming the step. That takes a token whose first job Oban has pruned and which names no parent: one made before tokens did, or one past a join or a multi-instance activity whose flow meets the task's at the same node. A process that is refused has to be started again.
- A retry commits whole or not at all. The instance, its tokens and their jobs were written one by one, so a failure part of the way left some branches running and others dead. It takes the instance's lock like every other step, and is refused when the instance passed to it was `:failed` as the caller read it and no longer is: a second press of the button put the steps of the first back again, or set a finished instance `:running`.
- Every token with one predecessor now names it in `parent_token_id`, not only those past a human task or on a non-interrupting boundary. A state export shows it.
- A step the sweep hands on after a human task keeps the task's outcome. The outcome travelled only in the lost job, so a gateway there took its default flow. The token past a task now names the task's token in `parent_token_id`. Where neither that nor the last job can say what was decided, the step is not handed on and is reported once (`"problem" => "outcome_unknown"`).
- One step the sweep cannot hand on no longer stops the sweep: it is logged, the others are handed on, and the sweep's job ends in an error naming how many failed. The sweep is `unique` while one is waiting or running, for ten minutes.
- The sweep reads running instances 200 at a time and their tokens in one query per batch. Tokens have an index on `instance_id` (`<table>_instance_index`, built concurrently and not led by the tenant), which every step reads by too. **A host runs `mix ash.codegen` and migrates.**
- An advance job whose claim, or whose taking back of a dead worker's claim, the database refuses now fails, so Oban retries it. Every error there was read as another worker's win (`{:ok, :lost_race}`), which completed the job and left the step to nobody. Only a token that has moved or is gone is a lost race (`AshBpmn.Resources.Token.StatusChanged.lost?/2`).
- Add `config :ash_bpmn, host_lock: {module, function, args}`, for a host whose writes take a lock of their own, such as an audit log written in order. The engine takes that lock before any of its own (`AshBpmn.LockOrder`), so a step and a host transaction that has already written something no longer deadlock on an instance, a draft definition, a recurrence key or the sweep's lock (`40P01`). Nothing is configured by default, and then no lock is added.
- Claiming and delegating a task, taking back a stale claim and restarting an instance lock the instance first, as every other step does. A claim that met a completion of the same task, and a sweep that met the slow worker it was recovering from, could deadlock. A restart whose instance stopped running while it waited is refused.
- Add `AshBpmn.Changes.StartProcess`, an `after_action` change that starts a published process with the action's record as its subject, in the action's transaction. Options: `process:`, `correlation:`, `started_by:` and a required `execution_context:` that an action's own context value overrides. Additive.
- Add `AshBpmn.ExecutionContext.from_context/1`, which reads the execution context from an action's context map and answers `{:error, :missing}` or `{:error, :unknown}` for anything that is not one of the four. Additive.
- Require ash 3.39.1 and update ash_sql and yaml_elixir, clearing EEF-CVE-2026-126333, EEF-CVE-2026-135701, EEF-CVE-2026-137159, EEF-CVE-2026-140867 (ash), EEF-CVE-2026-128360 (ash_sql) and EEF-CVE-2026-140436 (yaml_elixir).
- The toolbar of the designer and the viewer wraps on a narrow screen. Its title row and its buttons stayed on one line, so on a phone (390 px wide) the buttons reached past the edge and made the whole page wider than the screen. The toolbar and each of its rows now wrap, and a button keeps its label on one line. `dev/screenshots/phone_width.mjs` opens the designer and the viewer in the demo app at 390 px and fails when either is wider than the screen. No change at a desktop width.

Requires Elixir 1.20 or later.

Nothing has been released yet. Everything below is the initial body of work.

### Features:

- **A recurring process supersedes its own open run.** A process can declare
  `<ash:recurrence key="..." mode="supersede"/>` on the process element. A new
  instance then supersedes the earlier instances still running for the same
  process key, tenant, execution context and key value (FEEL over the subject,
  evaluated at start; a shadow or scenario run never ends a live run),
  in the start's own transaction: each becomes `:superseded` with
  `superseded_by_instance_id`, its open tasks are cancelled with a
  `:task_cancelled` event carrying the reason and the new run, its call-activity
  children are cancelled, and it gets an `:instance_superseded` event. A run
  with a claimed task is left running and listed in the new run's
  `:instance_started` event. A failed start supersedes nothing, and a null key
  refuses the start. Instances now carry `process_key` and `recurrence_key`
  (new columns; a host runs `mix ash.codegen`). The designer keeps the element
  on save.

- **A timer's moment comes from data (DESIGN.md §11.3, §11.4).** `ash:timer`
  takes `duration` (an ISO 8601 literal or a FEEL expression beginning `=`) and
  `date` (an expression returning a date and time with an offset), and BPMN
  `timeDuration` and `timeDate` on catch events and timer boundaries take the
  same forms. An expression is evaluated once, when the timer is armed, against
  the node's `ash:load` subject in the instance's tenant, and the instant is
  recorded. Missing or ill-typed data is a timer incident: the instance fails at
  the node with a `:timer_unresolved` event and is not retried, and
  `retry_instance/2` asks again. A moment already past fires at once with
  `"late" => true`, or with `ifPast="skip"` writes `:timer_skipped` and a ledger
  row cancelled `:past`. Every firing carries a stable key,
  `<task or token>/<node>/<index>/<repetition>`, and a timer boundary now writes
  `:timer_fired` like every other timer. `until="claimed"` ends a timer at the
  claim (ledger reason `:claimed`). The timer ledger gains the cancel reasons
  `:past`, `:claimed` and `:rescheduled`, and a job records its own ledger row by
  id, so two timers of one kind on a task no longer collide. Definitions in the
  original forms compile to exactly the graph they did before. The designer's
  moddle descriptor declares the new attributes and `ash:schedule`, so bpmn-js
  no longer drops them on save.

- **Bounded cycles, and `AshBpmn.reschedule_timers/2` (DESIGN.md §11.3).** A
  reminder (`ash:timer kind="remind" cycle="R3/PT24H"`) and a non-interrupting
  timer boundary (`timeCycle`) may repeat from 1 to 100 times; an expression may
  return `R<n>/<date-time>/<duration>`. One repetition is armed at a time, each
  with its own ledger row and key, by the firing of the one before, and none
  once the activity has ended. Missed repetitions are skipped in one
  `:timer_skipped` event with a count. A redelivered firing arms one next
  repetition, not two. `R/...`, cron, a literal start, and a cycle on an
  escalation, an expiry, an interrupting boundary or a catch event are refused.
  `reschedule_timers/2` re-evaluates the armed data-driven timers of a subject's
  running instances, moves the changed ones under the same key (ledger reason
  `:rescheduled`), follows `ifPast`, leaves fired and literal timers alone,
  writes one `:timers_rescheduled` event per instance and returns
  `{:ok, count}`. Timer boundaries now have ledger rows (kind `:boundary`),
  cancelled when their activity ends, and a firing whose ledger row was
  cancelled does nothing even if its job escaped Oban's cancel. A reminder's
  event, ledger row and next repetition now commit in one step, so a
  redelivered reminder whose first delivery finished writes nothing.

### Bug Fixes:

- **The designer authorizes every write as the actor.** Save, Publish, Discard
  and Customize went through the definition's actions under the engine scope,
  so the engine bypass allowed them and mounting the page was the only check.
  Each of them now asks `Ash.can?/3` first, as the actor and without the
  engine's mark, so the host's own policies on its definition resource decide:
  `:create` for a first save and for Customize, `:save_xml`, `:publish` and
  `:discard` on the draft. With no actor, or any answer other than yes, nothing
  is written and the flash says why. The `:actor` option, documented but never
  read, now supplies that actor (the `:current_user` assign otherwise). A host
  whose definition resource carries only the engine bypass must add policies
  that let its authors run those four actions.
- **In inline mode, a process a trigger starts takes its first step once the
  start has committed.** The sweep starts an instance and writes its dispatch row
  in one transaction per event, and a re-drive in its action's transaction.
  Production Oban runs the first advance after that transaction commits; inline
  mode ran it when the start's own step returned, inside that transaction and
  before the dispatch row existed, so a step that reads the dispatch that
  started it (to decide its authority, say) found none, and a failing first step
  was recorded as a failed start (`:decision_error`). Both transactions are now
  the outermost step (`AshBpmn.Runtime.Step.boundary/1`, new): what the steps
  inside defer runs once they commit, and nothing runs when they roll back. A
  first step that fails leaves the dispatch `:started` and raises from the sweep
  (or the re-drive), as other inline chains report their failures. Production
  mode is unchanged.
- **`reschedule_timers/2` no longer moves a timer whose data has not changed.**
  It counted a duration, and a cycle with no start, from the ledger row's
  `inserted_at`, which every reschedule and every repetition rewrites, so each
  call pushed those timers later by the time since the last write. Timers now
  carry `"armed_at"`, the instant they were first armed, through every
  repetition and reschedule, and reschedule counts from it. Rows armed before
  this change count from their own `inserted_at` once, then keep that.
- **A timer reads the task's follow-up date, and its due date when it comes
  from the expiry.** `task.follow_up_at` was always null at arming, and
  `task.due_at` was null when the due date fell back to the expire timer, so a
  diagram written to DESIGN.md §11.3 failed every instance with
  `:timer_unresolved`. The order is now: explicit due date, the expire timers
  when the due date falls back to them, the follow-up date, every other timer.
  The schedule is also resolved before the resolver is asked for candidates.
- **A signal escalation fires once per key.** A redelivered `signal=` escalation
  threw its signal again and wrote a second `:timer_fired`. The throw now
  commits with its event and ledger row under the instance's lock, and a
  redelivery finds them and does nothing. A throw that fails leaves the ledger
  row scheduled for the retry and closes it only on the final attempt.
- **A firing checks again, under the lock, that its work is still live.** A
  remind, escalation, expiry, boundary or catch firing that read "open" and
  "scheduled" before a completion, cancel, claim or reschedule committed used
  to go ahead once it had the lock: a reminder for a completed task, a branch
  beside a finished activity, a wake at an instant a reschedule had moved. The
  task, the token and the ledger row are now read again inside the step.
- **An expiry and an interrupting boundary end the task's other timers.** Their
  reminder, escalation and boundary rows stayed `:scheduled`, so the ledger
  said they were armed and `reschedule_timers/2` re-armed them for a dead task,
  or refused the host's update because the dead task's expression no longer
  resolved. Expiry cancels them with the new reason `:task_expired`, an
  interrupting boundary with `:task_cancelled`.
- **A notifier can say a notice failed for good, or reached only some people.**
  `TaskNotifier.deliver/2` may answer `{:error, {:final, reason}}` (written at
  once as `:notice_failed` with `"final" => true`, not retried) and
  `{:ok, %{not_reached: [{principal, reason}]}}` (`:notice_delivered` names only
  those reached; nobody reached is `:notice_failed`). A host that would not
  retry had only `:ok` to answer, so a notice nobody received was recorded as
  delivered. Both answers are additive: `:ok` and `{:error, reason}` mean what
  they meant.
- **An escalation of a claimed task names its holder, and a decision made on an
  escalation's authority says so.** `:task_escalated` carries `"held_by"` and
  `AshBpmn.Notice` a `holder`, because the people added cannot act until the
  holder delegates. `:task_claimed` and `:task_completed` carry
  `"authority" => "escalation"` and the `"escalation_keys"` when the actor was a
  candidate only because an escalation added them.

- **A malformed `ash:timer` is a compile error naming the node.** A timer with
  no unit or no kind was dropped, a misspelled kind compiled and failed at run
  time, `hours="2.5"` raised inside the compiler, and `signal` on a reminder
  was ignored. Each is now refused at publish, as are an unknown attribute,
  more than one moment, and `ifPast="skip"` or `until="claimed"` on an expiry.

- **Inline-mode timer storage survives concurrent tests.** `TestJobs`
  created its ETS table in whichever process stored the first timer, so the
  table died with that process (usually a test) and took every other test's
  stored timers with it, and two async tests storing their first timers at
  once raised "table name already exists". A process registered as
  `:ash_bpmn_test_jobs_owner` now creates and holds the table for the life of
  the VM, and a caller that loses the race to start it waits for the winner.

- **Only a publish runs a subscription's `:supersede` (behaviour change).**
  `:supersede` is the half of a publish that retires the previous version and
  stamps its `retired_sequence`. It is an update action, so a host policy
  that let someone update subscriptions (`action_type(:update)`, say) let
  them run it directly: retire a live version that nothing replaced, at a
  boundary they chose. It now refuses every caller except
  `SupersedePredecessor` running inside the publish's transaction
  (`AshBpmn.Resources.Subscription.SupersedeFromPublish`), whatever the host's
  policies grant, `policies?: false` included, and `retired_sequence` is a
  private argument that no public interface can supply. The engine bypass
  still lists `:supersede`, so the publish's own call is authorized as
  before. Retire a version on its own with `:retire`.

- **The dialyzer job gates again.** CI reported 59 calls to missing
  functions (`Enum.__in__/2`, `:elixir_quote.validate_quote/1` and
  `unquote/1`) because the PLT cache key had no Elixir version in it: the
  step read the second line of `elixir --version`, which is blank, so a PLT
  built under an earlier Elixir was restored as an exact hit. The key now
  takes `System.version()` and the step fails if it comes out empty. With a
  fresh PLT, `mix dialyzer --format short` reports nothing, so the job is no
  longer advisory and fails the build on new warnings.

- **A funnel that raises leaves a failed row, and the cursor waits for it
  (behaviour change).** The sweep used to log the exception and move its
  cursor past the event, which then left no trace. It now writes a `:failed`
  dispatch with reason `:funnel_error` and the message in a new `error`
  column, in a fresh transaction, for each subscription the event could have
  reached, and advances only after that row exists. If the row cannot be
  written the job raises and the cursor stays.

- **Publishing a subscription's next version retires the previous one
  (behaviour change).** Both used to stay published, so every matching event
  started a process under each. The publish now retires the published
  versions of the key in the same transaction and stamps the tenant's newest
  event sequence as the boundary: `effective_sequence` on the new version,
  `retired_sequence` on the old. The sweep still dispatches the backlog before
  the boundary under the old version, once. New optional
  `AshBpmn.EventSource.latest_sequence/1` callback; without it the boundary is
  found by paging the log.
  The trigger index lists published versions only, so while the sweep offers
  a retired version the funnel no longer gates on it: a backlog whose new
  version watches another resource or action type, or has been disabled, is
  still dispatched, and a funnel error in it still leaves its failed row.

- **Trigger depth reaches the instance and what it writes.** The correlator
  now starts each instance with `trigger_depth` set to its dispatch's depth
  (its moduledoc said it could not). Service tasks receive it as
  `ctx[:trigger_depth]`, `ash:call` callables as
  `context.ash_bpmn.trigger_depth`, and a signal row's own `depth` now counts
  as the hop it is. A signal row is now recognised whichever spelling the
  adapter gives its resource (`"MyApp.Signal"` or `"Elixir.MyApp.Signal"`);
  before, only the prefixed one matched. A host that stamps the value into the audit metadata of
  what a process writes bounds a process that writes the resource its own
  subscription watches.

- **A failed dispatch can be re-driven (behaviour change).** The
  `(subscription_id, event_id)` unique index now excludes `:failed` rows, and
  `Correlator.dispatch_event/4` takes `redrive: true`. An ordinary sweep still
  treats a failed row as the record and does not retry it. Hosts regenerate
  the index with `mix ash.codegen`.

- **The generated engine bypass covers only the generated actions (behaviour
  change).** It used to authorize any action carrying the engine's mark,
  including actions a host added to a generated resource and kept for people.
  `AshBpmn.Checks.AshBpmnInteraction` now takes `actions:`, and every macro
  passes its own list (`engine_actions/1`). A host action reached with
  `AshBpmn.Scope.engine/2` needs a host policy now.

- **A reconnect no longer replaces unsaved edits in the designer.** Entering
  the route pushes `load_xml` again on every reconnect, and the hook imported
  it over whatever was on the canvas. That push now carries `route_key`, and
  the hook keeps a canvas with unsaved edits to the same key. It also skips
  the second import of the same document on connect, and importing no longer
  reports the canvas as modified. Revert, Customize and Discard still replace
  the canvas.

### Features:

- **A host can resolve which definition a call activity's child runs.**
  `AshBpmn.DefinitionLoader` gains an optional `resolve/3`: a new instance
  started by key with no version pinned (a call activity's child, or
  `start_instance(process: key)`) runs the definition it names. A host that
  ships baseline processes centrally uses it so a tenant's call activity
  reaches the definition that tenant runs. `:default`, or no callback, keeps
  the latest published definition in the caller's scope; `{:error, reason}`
  fails the start like any child that could not start.

- **`AshBpmn.TaskNotifier`, `AshBpmn.Notice` and `AshBpmn.Config.task_notifier/0`**
  (DESIGN.md §11.7). A remind timer delivers a `:remind` notice, an escalation
  an `:escalated` one, and an expiry an `:expired` one, to the assignee or the
  candidates (plus anyone just added), minus exclusions. Delivery runs after the
  timer's writes commit, is retried with the same key, and is recorded as
  `:notice_delivered`, `:notice_failed` or, with no notifier,
  `:notice_undelivered` plus `[:ash_bpmn, :notice, :undelivered]` telemetry.
  Nothing is delivered for a completed or cancelled task. No new columns.
- `RequireApproval` accepts `remind_in`.
- **A called child that ends at a terminate end releases its parent.** A
  terminate end marked the child completed without waking the call activity
  waiting on it, so the parent waited forever.

- **A message catch can match on a payload nested deep in the event.** The
  correlator read an event context at the record depth, so
  `data.record.request.subject_id` was null and the catch never fired. Event
  contexts are now read through `AshBpmn.Feel.event_value/1`, deep enough
  for a nested payload.

- **Every branch of a parallel fork carries the token's routing.** A value
  promoted before a fork used to be lost on its branches, so a branch that
  read it (a user task's candidates, a message catch's correlate) saw
  nothing. A fork now copies the routing onto each branch, as a sequence
  flow does. The same holds past a completed user task: the token that leaves
  it carries the routing that entered it.

- **A user task's clauses can read the token's routing.** The assignment
  resolver's context now carries `:routing` for a diagram's user task: the
  scalars earlier nodes promoted. A business rule task can name the role that
  approves and the person who asked, and the task's candidates and exclusions
  read them (`of="routing.approver_role"`, `who="routing.requested_by_id"`), so
  the rule stays in the decision.

- **A user task's due date and follow-up date are data (`ash:schedule`).**
  `<ash:schedule due="..." followUp="..."/>` inside a user task's
  `ash:taskConfig` takes an ISO 8601 duration from the task's creation, or a
  FEEL expression (after a leading `=`) that returns a date-time with an
  offset. Both are compiled at publish and evaluated once, when the task is
  created, into `HumanTask.due_at` and a new `HumanTask.follow_up_at`. They
  trigger nothing by themselves. Without `due`, a task's expire timer instant
  is its `due_at`. An expression that answers null or something that is not an
  instant fails the instance at the task with a `:timer_unresolved` event and
  is not retried; the task is not created. A literal date, months or years in
  a duration literal, a zero duration, an unknown attribute and a second
  `ash:schedule` are compile errors naming the node. See DESIGN.md §11.5 and
  "Due and follow-up dates" in the running-processes guide. The designer keeps
  an `ash:schedule` through Apply; its panel has no fields for it yet.

- **`HumanTask` gains `follow_up_at`, `overdue?`, `:overdue` and
  `:follow_up_due` (new column: run `mix ash.codegen`).** `:overdue` reads open
  and claimed tasks whose `due_at` has passed, longest overdue first;
  `:follow_up_due` those whose `follow_up_at` has come. A task with no due date
  is in neither. The macro adds the `follow_up_at` column and a partial index
  on `due_at` over open and claimed tasks, so a host takes this release with
  `mix ash.codegen` and a migration. `RequireApproval` accepts
  `follow_up_in`, and an approval with `expire_in` but no `due_in` now takes
  the expiry instant as its `due_at` (it was nil).

- **The escalate context carries the tenant, the instance and the people.**
  `escalate/2` used to receive `instance: nil`, `subject: nil` and no tenant.
  It now receives `:tenant`, `:instance`, `:subject` (loaded with the node's
  `ash:load`), `:task`, `:candidates`, `:exclusions` and `:timer` (`kind`,
  `index`, `repetition` and a `key`, `"<task id>/<node id>/<timer
  index>/<repetition>"`, stable across retries of one firing). The callback's
  contract is unchanged. Timer jobs carry their `"index"` in their args; a job
  armed before this release is read as the first timer of its kind.

- **The resolver context carries `:tenant` and `:decisions`.** `:decisions`
  maps the node id of each task already completed in the instance to its
  `decided_by_id`, `outcome` and `task_id`, read once when a user task is
  created. A resolver can answer `<ash:exclusion who="decided_by:Review_1"/>`
  from it, so a second review leaves out whoever made the first. See "A second
  review that leaves out the first reviewer" in the assignment guide.

- **`AshBpmn.Diff` compares two process definition versions by meaning.**
  `diff(old, new)` reads the compiled graph, never the XML, and returns plain
  maps (`aspect`, `kind`, `subject`, `option`, `from`, `to`) for each step
  (node) added, removed or changed property by property, each sequence flow
  likewise, and a changed start node. `aspects/0` lists what it compares with
  English labels for a host to translate. Moving shapes or reformatting the
  document is not a change.

- **Failed trigger dispatches are re-driven by a resource the host
  instantiates.** `AshBpmn.Resources.Redrive` is a macro like `Dispatch`
  (`domain:`, `repo:`, `table:` defaulting to `"bpmn_redrives"`, `base:`,
  `base_opts:`, `tenant?:`) with `:record`, which drives one failed start
  dispatch again under the subscription version on its row, and
  `:redrive_failed`, which drives every failed dispatch whose event lies in a
  range of the tenant's log (by sequence, by time or both; one bound is
  required). Each re-drive is a row: who asked (`redriven_by_id`, or the
  base's own creator column with `redriven_by?: false`), the version, the
  event, and the outcome (`:started`, `:already_started`, `:not_started` or
  `:no_authority`) with its reason. It starts an event at most once, skips a
  disabled version, and holds the tenant's sweep lock while it runs the
  funnel. An optional `authority:` `{module, function, args}` lets a host
  re-check, at the re-drive, an authority the version runs on. The macro
  generates no engine bypass: who may re-drive is the host's policy. The
  engine half is `AshBpmn.Triggers.Redrive`. New optional
  `c:AshBpmn.EventSource.event/2` callback fetches the one event; without it
  the event is read at the dispatch's sequence through `stream/3`.
  `AshBpmn.Triggers.SweepWorker.context/2` and `lock_tenant/2` are public,
  for running the funnel outside a sweep.

- **The trigger sweep reports its lag and each start's latency itself.**
  Each sweep batch's `[:ash_bpmn, :triggers, :sweep]` event now carries
  `lag`, the events of the tenant's log beyond the cursor, when the adapter
  implements the optional `c:AshBpmn.EventSource.latest_sequence/1`. A dispatch
  that starts a process emits `[:ash_bpmn, :triggers, :dispatch, :start]`
  with `latency`, the native time from the event's `occurred_at` to the row,
  and metadata `tenant`, `kind` and `subscription_id`. A host declares
  metrics over these names instead of attaching its own handler. See
  `AshBpmn.Triggers.Telemetry`.

- **A task nobody can act on is answered, not left to sit.** A user task, or
  a `RequireApproval` task, whose candidates minus its exclusions leave
  nobody used to be written with no candidate rows and stay open for ever.
  A resolver may now implement the optional `no_eligible_candidate/2`: it is
  called at task creation with the node, the specs, the resolved candidates
  and the excluded ids, and returns fallback principals. The engine subtracts
  the exclusions from them again, writes the task with what remains, and
  records a `:no_eligible_candidate` process event naming the task, with the
  counts, the excluded ids, whether it escalated and any error the fallback
  returned or raised. A resolver without the callback sees no change.

- **The hooks are exported with the events they handle.** `priv/js/hooks.js`
  maps each hook's registered name to the events it passes to `handleEvent`
  and a `load` that fetches its code, with no top-level imports of its own —
  importing it never pulls in bpmn-js. A host registers both hooks from one
  module, or loads their code lazily by subscribing to `events` before the
  code arrives. A test reads the module and the hook sources and fails when
  the events drift or a `load` misses its file.
- **A call activity's child is accountable to whoever started the parent.**
  The child instance's `started_by_id` is its parent's, as its subject and
  trigger depth already were, so work a person started still names that person
  when it is broken out into a child process (and a grandchild). Before, the
  child was started under the engine's system actor and named nobody. A
  parent that names nobody passes nobody on; an instance started directly
  keeps the `started_by_id` (or actor) it is given.

- **Call activities can pin their child's version.** `ash:process` takes the
  `ash:decision` vocabulary: `binding="latest"` (the default) starts whatever
  is published under the key when the token arrives, `binding="pinned"
  version="N"` starts version N for as long as it stays published. A pin with
  no version, a version with `latest`, and a version that is not a positive
  integer are refused at compile time. `start_instance/2` takes `:version`
  beside `:process`, and `:child_started` events record the child's
  `child_definition_id`. Snapshots of diagrams that say nothing are unchanged.
- **Timer boundaries on receive tasks and call activities.** A deadline on a
  wait for a message or for a child process, interrupting or not, with the
  same semantics as on a user task. The wait stays a parked token and a
  scheduled job; whichever of the deadline and the wake claims the token first
  wins. An interrupting boundary on a call activity cancels the child instance
  and its own call tree in the same step, each with an `:instance_cancelled`
  event whose data names the boundary. A boundary on an intermediate message
  catch event is refused with a pointer to the receive task, since BPMN
  attaches boundary events to activities only.
- **Business errors and error boundary events.** A service or send task's
  callee can now throw a business error by name: an `ActionInvoker` returns
  `{:error, {:bpmn_error, code, details}}`, an `ash:call` callable returns an
  `AshBpmn.BpmnError`. An error boundary on the task whose `bpmn:error` has
  that `errorCode` catches it and the process leaves by the boundary's flow; a
  call activity's error boundary catches a child that reached an error end
  event with that code. A business error nothing catches fails the instance
  at the task at once, without retrying (`:action_failed`, reason
  `"unhandled_error"`). Any other `{:error, term}` is a fault and is retried
  as before. Error boundaries attach to service, send and call activity
  nodes, always interrupt, and must name a declared error with an
  `errorCode`. A parent whose child ends in an error end event no longer
  waits forever when nothing catches it: it fails at the call activity.
- **A stable invocation key for service and send tasks.** Both bindings now
  receive `{instance_id, token_id, node_id}`: the `ActionInvoker` at
  `ctx[:invocation_key]`, an `ash:call` callable in its action context at
  `context.ash_bpmn.invocation_key`. A redelivery of the advance job (a retry, a
  recovered claim, `retry_instance/2`) carries the same key; the next execution
  of the node carries a new one. A host records an invocation's result under
  the key to make a redelivery return it rather than redo the work.
- **Who acts on a human task is checked by the engine.** `claim_task/2`,
  `complete_task/2` and `delegate_task/2` check candidacy and holding (see
  Breaking changes), team candidates included: a resolver's optional
  `team_ids/2` callback (or a `:team_ids` list on the actor) tells the engine
  which teams a person is in. The checks live in `AshBpmn.Candidacy`. Both
  reference hosts had rebuilt them; they no longer need to.
- **A candidacy read on the generated `HumanTask`.** `:awaiting_actor` returns
  the open tasks the actor or one of their teams is a candidate for and the
  claimed tasks they hold, leaves out tasks that exclude them, and returns
  nothing with no actor. The narrowing is a filter on the query, so
  `Ash.count/2`, `Ash.aggregate/3` and counted pages on an `:awaiting_actor`
  query agree with it (a relationship aggregate naming it as `read_action`
  does not narrow), and the read
  paginates (offset or keyset, optional). It uses the actor the query runs as,
  so a query built without one and read or counted with one still narrows.
- **`has_many :candidates`** on the generated `HumanTask` when the macro is
  given `task_candidate: MyApp.TaskCandidate`.
- **`HumanTask.outcomes`**, a calculation: the outcomes the task's BPMN step
  declares, read from the definition its instance pinned, for an outcome
  picker. `nil` for a standalone approval, whose outcomes are not stored.
- **Discarding a draft.** Definitions gain a `:discard` destroy action (code
  interface `discard/2`) that removes a draft and refuses everything else: the
  validation names the problem, and a `status = 'draft'` filter on the delete
  makes the rule hold at the database, so a stale struct cannot take a row that
  has been published since. The designer offers "Discard draft" on a stored
  draft and falls back to the scope's published definition, the baseline, or
  the template.
- **The live process flight view.** `AshBpmn.FlightView` gives hosts the three
  pieces a live process view is built from: `mermaid/2` renders a published
  definition as a mermaid flowchart whose node ids are the definition's own
  element ids (so overlays positioned by mermaid node id land on the element
  the token is standing on); `token_positions/2` reports one entry per live
  token across a definition's instances, carrying the node id, the token
  status, and the instance's subject passthrough (`subject_type`/`subject_id`
  — join keys the host resolves into records itself); and the subscription
  contract broadcasts every token transition — create, claim, park, wake,
  consume, kill, reactivate — on `bpmn:tokens:definition:<id>` and
  `bpmn:tokens:instance:<id>` PubSub topics after the write commits. Set
  `config :ash_bpmn, pubsub_server: MyApp.PubSub`; with none configured the
  broadcasts are no-ops and the documented fallback is polling the query, which
  is what the built-in viewer LiveView already does. See
  [the flight view](documentation/topics/flight-view.md).
- **Authorization and tenancy are wired, not merely declared.** The engine's own
  writes carry `AshBpmn.Scope.engine/2` — actor, tenant, and a private context
  flag — instead of `authorize?: false` at ninety call sites, and every generated
  resource declares one bypass on `AshBpmn.Checks.AshBpmnInteraction` so the
  engine's authority is visible in the policy set rather than routed around it.
  `AshBpmn.start_instance/2` now honours the `:tenant` option it always
  documented, and background jobs carry the tenant and the BPMN domain in their
  args. Resource macros take `:base`/`:base_opts`, so a human task can inherit a
  host's base resource. See
  [authorization and tenancy](documentation/topics/authorization-and-tenancy.md).
- **In-flight instances can be moved onto a new definition.**
  `AshBpmn.StateExport` writes down what is running, `AshBpmn.Migration.Classifier`
  says per instance whether it can continue, and `AshBpmn.restart_instance/2` acts
  on the `needs_restart` verdict: the old instance moves to `:superseded` — its own
  status, keeping its tokens and events and naming its successor — while a new
  instance of the target definition starts at that definition's start node. Nothing
  about how far the old run had got crosses, deliberately; everything abandoned,
  down to the parked waits nothing will now wake, is written into the process event
  log. See `AshBpmn.Migration.Restart`.
- Six host-instantiated resources for process definitions, instances, tokens,
  human tasks, task candidates and process events.
- A BPMN XML compiler (Common Executable subset) producing an immutable,
  JSON-able graph snapshot with precise compile errors.
- A durable token interpreter: Oban-driven node execution, parallel fork/join,
  exclusive gateways with an `ash` expression language, human tasks with
  materialized candidates and maker-checker exclusion, cancellable timers.
- An embedded bpmn-js designer (LiveView hook + server-rendered config panel)
  and read-only instance viewer.
- A runnable demo application under `dev/` — a real Phoenix server mounting the
  designer and viewer against Postgres — plus the screenshot script
  that produces the images in the documentation.

### Refactors:

- **The viewer hook waits on one import promise.** A `highlight` pushed before
  the diagram finished drawing used to sit in `_pendingHighlight` until the
  import resolved and replayed it. The hook now keeps the import's promise and
  the highlight handler waits on it; a new import replaces the promise, and a
  failed one settles it, so no handler waits on an import that never finishes.
- **Both hooks share one marker helper and one error guard.** The designer's
  error markers and the viewer's token markers cleared and re-applied their
  `bpmn-js` markers with the same two loops apiece — now one `swapMarkers`
  does it, returning what it marked so a clear removes exactly that. The
  identical `try`/`catch`-and-report blocks in every handler and applier are
  one `guardErrors` instead. (The designer's import chain was already one
  routine, `importOntoCanvas`, shared by the connect and `load_xml` paths.)

### Fixes:

- **A receive task's lookback scan delivers only the events the wait
  subscribed to.** The scan read every event in its window and woke the token
  on any whose `match` expression carried the token's key, whatever its
  resource or action, so an earlier event of another action on the same
  record could stand in for the reply. `Correlator.deliver_one/4` now checks
  the event against the token's `subscription_signature` first, as the live
  path's query does: the subscribed resource and action, or any action when
  the subscription names none. A token with no signature is never woken by it.
- **A receive task's lookback scan reads the event source as its contract says.**
  `AshBpmn.EventSource.stream/3` returns `{:ok, {events, last_sequence}}`. The
  scan a token with a `lookback` window makes as it parks treated the answer as
  a bare list and raised on any conforming adapter, so a window never delivered
  an event that came first. The scan now reads the tuple; the test source that
  returned a bare list (and hid it) returns the contract's shape.
- **Parallel joins wait for every incoming branch, however long it is.** A
  join used to look only at its immediate source nodes, and only for `:active`
  and `:executing` tokens. A sibling branch two or more nodes long, or one
  parked (`:waiting`) on a user task, receive task, timer or call activity,
  looked as if it would never arrive: the join fired at the first arrival and
  again when that branch arrived, so the node after the join ran twice, the
  first time early. A join inside a loop also counted every earlier pass's
  arrivals as this pass's. Behaviour change: a join now fires exactly once,
  when no live token can still reach it — none on any node with a path to it
  (boundary events included), none at the join with its advance still to run,
  and no other join upstream still holding arrivals. Each arrival is recorded
  as a `:node_entered` event with `"join" => "arrived"`, and each firing as a
  `:node_completed` event whose `"arrived_token_ids"` names the arrivals it
  used, so each pass through a join uses that pass's arrivals only. A branch
  taken somewhere else after its sibling arrived (an exclusive gateway
  choosing the other path, an error boundary leading to an end) still releases
  the join, now from whichever step took it away. A user task completed
  straight into a join now enters the join like any other node instead of
  judging it by a rule of its own. A join in an instance that is not
  `:running` waits. No schema change.
- **`FlightView.token_positions/2` reads as the actor it is given.** The
  instance and token reads were marked as engine work even with an `:actor`,
  so `AshBpmn.Checks.AshBpmnInteraction` bypassed the host's policies and a
  flight view drawn for a signed-in person showed every instance's tokens.
  With an actor the reads are now that actor's and the host's policies filter
  them. A pinned definition the actor may not read leaves the definition key,
  version and node metadata nil. With no actor nothing changes: the read is the
  engine's own.

- **Concurrent claims: exactly one wins.** `:claim` validated the status of the
  struct it was given and nothing else, so two people claiming one task at once
  both succeeded, and the second overwrote the first's assignee. The claim's
  UPDATE now matches only an `:open` row, and `claim_task/2` writes the claim
  and its `:task_claimed` event in one transaction. `delegate_task/2` writes the
  delegation and its event in one transaction too.
- **Counting `:awaiting_actor` counts the actor's tasks.** The read narrowed
  in a `before_action` hook, which `Ash.count/2`, a page's count and query
  aggregates never run, so they counted every open or claimed task in the
  tenant: a board in the clinic demo showed "Open 288" above one card. The
  candidacy test is now the private `:awaits_actor?` expression calculation,
  which the read's preparation filters on and Ash builds for the actor the
  query runs as.
- **Team candidates can claim.** `claim_task/2` gathered the actor's team ids
  and then matched only `:user` rows; `my_tasks/2` had the same filter.
- **The demo app's migrations match its resources.** `mix dev.setup` failed in
  the seeds on a fresh database (`column b0.parent_instance_id does not
  exist`) and `/instances` returned 500.
- **A failed service task no longer wedges its instance.** The advance job
  claimed the token, the node raised, and nothing handed the claim back: every
  Oban retry found no `:active` token and crashed on it (`BadMapError` /
  `KeyError` on `nil`), and the instance stayed `:running` forever because the
  `max_attempts` check sat behind a claim no retry could make. A node failure
  now releases the token (new `:release` action, attempts kept) so the retry
  claims it; the last attempt -- the engine's `max_attempts` or the job's own,
  whichever comes first -- kills the token, marks the instance `:failed` and
  records `:action_failed` with the node, token, attempts and error. A job
  whose token is gone skips. A retry that finds its own token still
  `:executing` (the node died mid-job) takes it back once the claim is older
  than `config :ash_bpmn, claim_timeout:` (seconds, default 300) and snoozes
  until then; a first attempt finding it `:executing` is a redelivery and
  skips. A failure on the far side of a parallel join hands the new token to a
  job of its own. `AshBpmn.retry_instance/2` now resumes a `:failed` instance
  (new instance `:resume` action), reactivates only the tokens the engine gave
  up on, and gives them a fresh attempt budget.
- **A node step is atomic.** Advancing a token through a node -- the token's
  transition, its successors, the instance's status, the process events, tasks,
  candidates, timer ledger rows and the Oban jobs for the next steps -- now
  commits as one transaction (`AshBpmn.Runtime.Step`), so a crash between two
  of those writes leaves none of them. Oban jobs are inserted inside the
  transaction and dropped with it on rollback, provided the host's Oban uses the
  same repo as the BPMN resources. The host's own work (a service task's action,
  a business rule, an `ash:call`) still runs outside, between the claim and the
  step. Each step takes its instance's row `FOR UPDATE`, so two branches
  finishing at once can no longer each miss the other at a join or an end event.
  The same holds for starting an instance, completing a task, and the timer,
  boundary and catch-timer wakes, whose claim out of `:waiting` is now inside
  the step and rolls back with it. Because a failed step leaves nothing behind,
  a failure applying effects now takes the failed-node path (handed back, then
  `:action_failed`) instead of propagating. The node past a parallel join now
  runs in an advance job of its own instead of inline in the arriving branch's
  job. Inline test mode runs a job a step enqueued once the step commits, as
  production does; flight-view broadcasts are likewise sent after commit. A
  step goes ahead only while its job's claim is still current (status and
  attempt count, re-read under a row lock), so a worker that outlived its claim
  writes nothing and ends `{:ok, :claim_lost}`. `:claim`, `:claim_waiting` and
  `:release` are now compare-and-set in the `UPDATE` itself, so two concurrent
  claims can no longer both win under `READ COMMITTED`.
- **A call activity whose child cannot start no longer leaves its parent
  waiting forever.** The call activity parked its token, then started the child;
  when the start failed the park had already committed, so every retry found
  the token `:waiting` and skipped. The start is now part of the call
  activity's step, so its failure rolls the park back, and it resolves like a
  failed service task: handed back for Oban's retry, and on the last attempt the
  instance `:failed` with an `:action_failed` event naming the call activity and
  why the child could not start. (The subset has no error boundary on a call
  activity to route to instead.)
- **The sweep recovers tokens whose worker died holding the claim.**
  `AshBpmn.Runtime.SweepWorker` looked at `:active` and `:waiting` tokens only,
  so a token whose worker was killed after claiming it stayed `:executing`
  forever. A claim older than `claim_timeout` is now taken back with the new
  token `:recover` action -- a compare-and-set on the status and attempt count
  the sweep read -- recorded as `:sweep_recovered` (`"problem" =>
  "stale_claim"`) and its advance re-enqueued, in one step. The attempt count
  survives, so a node that kills its worker every time still exhausts
  `max_attempts` and fails its instance. A worker that was merely slow cannot
  advance the token twice: its step re-reads the token under a row lock and
  writes nothing unless the attempt count is still the one it claimed at (the
  job ends `{:ok, :claim_lost}`); its host action can run twice, which is why
  `claim_timeout` must exceed the slowest service task.

- Opening the designer writes nothing. It used to create a draft row the moment
  it was opened on a key with no draft, seeded from a starter template whenever
  the scope had nothing published -- so merely viewing a key that a host serves
  from somewhere else (a centrally shipped baseline) left a blank draft over it.
  The draft is now created by the first save, from the XML being saved. The new
  `:baseline` option lets a host say what a key runs when the scope has stored
  nothing for it; the designer shows that read-only, with a Customize button
  wired to the new `:customize` option.
- The starter template (`AshBpmn.Web.DesignerLive.template_xml/1`) carries a
  `bpmndi:BPMNDiagram`. Without one bpmn-js has nothing to draw and reports "no
  diagram to display". The key it is built from is escaped for the attribute
  it lands in.
- A service task or decision whose callee returns a struct no longer crashes
  promotion with `Protocol.UndefinedError`. Results are normalised to plain maps
  before promotion — recursively, leaving `Decimal`/`Date`/`DateTime` alone — and
  `ash:promote` names may be dotted paths (`from="urgent.probability"`), resolved
  through string and then atom keys at each level. Promoting a non-scalar now
  fails with an error naming the node, the path and the value's type, rather than
  raising. The gate is one module, `AshBpmn.Runtime.Promotion`, shared by every
  node kind that promotes; its atom-key fallback also no longer reports an
  output of `false` or `nil` as absent.
- `AshBpmn.Runtime.DomainResolver.resolve!/1` takes the domain a job names.
  Workers used to search the configured domains and take the first with all six
  resource kinds, which in an application with two BPMN domains advanced the
  second domain's instances against the first domain's tables.
- Token consumption reads its table from the resource rather than the literal
  `"bpmn_tokens"`, so the `table:` option every resource macro advertises is
  honoured. On a renamed table it previously updated nothing and surfaced as a
  match error.

### Breaking changes:

- **Effects run only in `:live` work** (`AshBpmn.ExecutionContext`). An
  instance records an `execution_context`, `:live`, `:scenario`, `:eval` or
  `:shadow`, given to `start_instance/2` as `:execution_context` and carried to
  call-activity children, restart successors and the instances a thrown signal
  starts; a triggered instance reads it from the event's
  `metadata.execution_context`. A service or send task, under either binding,
  calls its callee only when the instance is `:live`, and the callee is told
  (`ctx[:execution_context]`, `context.ash_bpmn.execution_context`). Outside
  `:live` it answers from the `<ash:stub>` its process declares, recorded as
  `:action_simulated`, or is refused. **A missing, unknown or unreadable context
  is refused, never assumed live**: the instance fails at the task with
  `:action_failed` (reason `"effect_refused"`) and `:effect_refused`, and is not
  retried. `decide/2` refuses to fire a standalone approval's action without
  `execution_context: :live`, before completing the task, with
  `{:error, %AshBpmn.EffectRefused{}}`. Instances and signals gain a nullable
  `execution_context` column (`mix ash.codegen`); existing rows read as no
  context. A host must stamp `:live` where it starts real work before taking
  this version, or every service task it reaches is refused. The designer's
  moddle descriptor declares `ash:stub`.

- **`escalate/2` answers whom to add, and the engine adds them** (DESIGN.md
  §11.6). The callback returns `{:ok, [principal]}` or `{:error, reason}`. The
  engine subtracts the task's exclusions, writes the rest as candidates in the
  task's tenant, never removes a candidate or the assignee, records
  `:task_escalated`, and delivers an `:escalated` notice. `{:ok, []}` records
  `:escalation_reached_nobody` and is not retried; an error, a raise or the old
  bare `:ok` records `:escalation_failed` and is retried. A host whose
  `escalate/2` sent its own message must now return the principals instead,
  and send through a `TaskNotifier`.
- **Timers that reach people are refused at publish when nobody is wired up**
  (§11.8). A draft with a `remind` timer needs `config :ash_bpmn,
  task_notifier: ...`; one with an `escalate` timer without `signal` needs the
  resolver's `escalate/2` and a notifier. `RequireApproval` with `remind_in` or
  `escalate_in` is refused, the same way, when the approval is requested.
  Definitions already published keep running, and their timers record
  `:notice_undelivered`.

- **Cancelling an instance cancels its call-activity children, in one step.**
  `AshBpmn.cancel_instance/2` now runs under the instance's lock as one
  transaction, and cancels every running instance below it in the call tree.
  Before, the children kept running, and a failure part-way left tokens
  killed on an instance still marked `:running`. It takes `:reason`, and the
  `:instance_cancelled` event's data, which was `%{}`, is now
  `%{"cancelled_by_id" => ..., "reason" => ...}` (plus
  `"cascaded_from_instance_id"` on a descendant). An instance that is not
  `:running` is refused before anything is written, where before its live
  tokens were killed and then the refusal returned. `cancel_instance!/2`
  raises the refusal instead of a `MatchError`.
- **`AshBpmn.complete_task/2` and `decide/2` check who is completing.** On an
  open task the actor must be a candidate (a candidate row for them or one of
  their teams, and not excluded); on a claimed task they must hold it. Before,
  anyone passed as `actor:` could decide any task, the requester included. A
  task with no candidate rows can now be decided by nobody through these
  functions. Refusals are `{:error, %ArgumentError{}}` and write nothing.
- **`AshBpmn.delegate_task/2` checks the holder and the delegate.** The actor
  must hold the task, and the delegate must be a candidate (for a `:team`
  delegate, a `:team` row for that team) whom the task does not exclude.
  Before, it checked neither, so delegating was a way around the candidate set,
  maker-checker exclusion included.
- **`HumanTask` gains `excluded_principal_ids`** (`{:array, :uuid}`, not null,
  default `[]`): the principals maker-checker subtracted when the task was
  created, kept so an excluded person cannot act through a candidate team.
  Hosts need the column: run `mix ash.codegen` (or add it by hand,
  `uuid[] NOT NULL DEFAULT '{}'`). Tasks created before have `[]`, which
  means their exclusions were not recorded: on an open or claimed task created
  before the upgrade, a requester who belongs to a candidate team can still
  claim, decide or be delegated their own request. If you have team
  candidates, let those tasks finish before you upgrade, or backfill the
  column for them from your resolver's maker-checker exclusions.
- **`HumanTask`'s `:claim`, `:complete` and `:delegate` actions are
  engine-only.** They refuse any call not made with `AshBpmn.Scope.engine/2`
  (`Ash.Error.Invalid`, "run by the engine"), whatever the host's policies
  allow. They take the assignee and the decider as inputs and check nobody, so
  a policy that let a person run them could get around maker-checker. Call
  `AshBpmn.claim_task/2`, `complete_task/2` and `delegate_task/2` instead.
- **`:complete` and `:delegate` refuse a task whose holder has changed.** Their
  UPDATE also matches on the assignee the action started from, so a completion
  racing a delegation fails once the task has passed to someone else, rather
  than recording the old holder as the decider on the new holder's task.
- **`:claim` and `:delegate` refuse a row that has moved on.** `:claim` now
  re-reads the row and filters its UPDATE on `status = 'open'`, and `:delegate`
  on `status = 'claimed'`; `:complete`, `:cancel` and `:force_complete` filter
  their UPDATE the same way as well as re-reading. A write from a stale struct
  that used to succeed now fails (`Ash.Error.Changes.StaleRecord`, or a "no
  longer open" validation error).
- **`AshBpmn.my_tasks/2` options.** `:principal_ids` is still matched against
  `:user` rows; team ids go in the new `:team_ids` option (matched against
  `:team` rows), or pass `:actor` instead of either. Tasks that exclude any of
  the ids are left out.
- **`AshBpmn.Web.TaskListLive` is removed**, with `AshBpmn.Web.TaskActions` and
  `AshBpmn.Web.DefaultTaskActions`, which existed only to serve it, and the
  stylesheet rules only it used (`.ash-bpmn-page`, `-section`, `-card`,
  `-card__title`, `-overline`, `-heading--lg`, `-form-row`, `-input--sm`). It
  read every task with the engine's authority and claimed, completed and
  delegated through the resource's own update actions with no actor, not
  through `AshBpmn.claim_task/2` and friends: no process event recorded who
  acted, and a completion cancelled no timers and never advanced the token.
  Both reference hosts had already replaced it.
  Present tasks from your own `HumanTask` instead: a candidacy read for the
  lanes, and claim/complete/delegate actions run as the person, calling
  `AshBpmn.claim_task/2`, `complete_task/2` and `delegate_task/2`. ash_bpmn
  takes no UI dependency for this. See
  [presenting tasks to people](documentation/topics/assignment-and-maker-checker.md#presenting-tasks-to-people)
  for the pattern and the checks the engine leaves to the host.
- `cancel_instance/1`, `cancel_instance!/1`, `retry_instance/1`,
  `retry_instance!/1` and `instance_report/1` take an options keyword as a second
  argument, for `:actor` and `:tenant`. Nothing has been released, so these
  change outright rather than growing a compatibility shim.
