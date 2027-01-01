<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Running processes

The engine is a token interpreter whose durability comes from Postgres and whose
scheduling comes from Oban. Nothing about a running process lives in memory.

## The advance loop

```elixir
AshBpmn.start_instance!(MyApp.Bpmn,
  process: "access_request",
  subject: request,
  actor: user,
  tenant: org_id,
  execution_context: :live
)
```

`execution_context: :live` says this is real work. Only a `:live` instance calls
its service and send tasks' actions; in `:scenario`, `:eval` or `:shadow` a task
answers from the `<ash:stub>` its process declares, or is refused, and so is a
task whose instance has no context at all (`AshBpmn.ExecutionContext`).

Starting an instance pins a definition: the one the host's
`AshBpmn.DefinitionLoader` chooses for the key, or the latest published one when it
does not choose. An event's start, a call activity's child and a restart with no
target ask the same way. It then creates the instance
row with one active token at the start node, and enqueues the first advance job.
From there, every token transition is the same job:

1. **Load and claim.** The job loads token + instance. A token not in `:active`
   state is a redelivery — skip. Claiming flips `:active → :executing` with an
   optimistic update; if another job won, the loser exits `{:ok, :lost_race}`. A claim
   the database refused is not a lost race: the job fails, and Oban retries it.
   This claim gate is the idempotency anchor for the whole engine.
2. **Read the snapshot.** Node lookup comes from `definition.graph` — never from a
   module. A definition whose source has been replaced still executes.
3. **Execute the node** (dispatch table below).
4. **Write, once.** Consume the token, create the next token(s), append process
   events, and insert the next advance job — all in one transaction, so a crash
   between steps is impossible rather than handled.

### Node dispatch

| Node | Behaviour |
|---|---|
| startEvent | follow outgoing flows |
| serviceTask | call `action_invoker.invoke(action, ctx)`; retry with backoff on error |
| userTask | create `HumanTask` + candidate rows + timers; token parks as `:waiting` |
| intermediateCatchEvent | park the token as `:waiting` and schedule its wake; see [timer catch events](#timer-catch-events) |
| exclusiveGateway | evaluate outgoing conditions (first match wins), else the declared default; branch taken is recorded as an event |
| parallelGateway (fork) | mint one child token per outgoing flow, sharing a `fork_id` |
| join | see below |
| endEvent | mark instance `:completed` with the end event's configured outcome |
| endEvent with `terminateEventDefinition` | kill every other live token first, then complete; see [terminating an instance](#terminating-an-instance) |

## The token lifecycle

A token is one live branch of one instance, and it is in exactly one of five
states:

| Status | Means |
|---|---|
| `active` | minted, with an advance job queued for it and nobody holding it |
| `executing` | an advance job has claimed it and is running the node |
| `waiting` | parked at a node that waits for something outside the engine |
| `consumed` | the branch moved on — the work at this node finished and the next token carries it |
| `dead` | the branch was cut off: attempts exhausted, the instance cancelled, or a terminate end event |

Every transition is its own action on the token resource, guarded on the status
the row has *in the database* rather than the one the caller happened to read, so
a redelivery or a racing worker loses at the transition instead of halfway
through the node.

### Why waiting is not a kind of executing

An `:executing` token is mid-flight: its job is either running right now or it is
lost, those are the only two possibilities, and both are the engine's problem to
solve. A `:waiting` token correctly has no job at all. It is parked because the
node it reached waits for something the engine does not control — a person, a
date — and sitting there for months is a healthy steady state, not a symptom.

Parking as `:executing`, which is what user tasks used to do, makes those two
indistinguishable. "Stuck" and "waiting" then look identical in the token table,
in an operator's query, and to the reconciliation sweep, which is why the sweep
can only afford to recover `:active` tokens: anything it found in `:executing`
was either a job to re-enqueue or an approval nobody had got to yet, with nothing
in the row to say which. A separate status is what makes "what is this instance
waiting for, and for how long?" a question Postgres answers.

Four columns come with the state, and they record what the token is *listening
for*, never what the subject said — the same line drawn for promoted signals:

- `parked_at` — when the wait began, which is the age of a wait somebody is now
  asking about.
- `subscription_signature` — the coarse key a wake is matched against. A timer
  catch sets `timer:<node_id>`; a user task leaves it nil, because nothing
  correlates to a user task — completing it names the token directly.
- `correlation_key` — the value an arriving event's key must equal, computed once
  at park so a subject edited during the wait cannot silently change what the
  token is listening for. Nil for both of today's waits.
- `lookback_until` — how far back a wake may reach for an event that arrived
  before the token parked. Nil means BPMN-strict, which is the default. The
  scan offers the token only events its `subscription_signature` covers, the
  same resource and action a live event must have.

### Leaving the waiting state

A parked token leaves in one of two ways, and neither of them is a timeout on the
token itself:

- **It is woken.** A user task's completion (or its expiry timer) claims the
  token out of `:waiting` by id; a timer catch event's Oban job claims its own.
  Waking is a different action from the ordinary claim, and admits only
  `:waiting` where the ordinary one admits only `:active`, so an advance worker
  can never race a normal claim into a parked token. The claim re-reads the row
  inside the transaction and one caller wins, so a redelivered completion or a
  re-run job loses there rather than routing the branch twice. Waking clears the
  four columns, because a running token still advertising a correlation key is a
  claim about the present that is no longer true, and whoever queries the table
  next will believe it.
- **It is pruned.** A terminate end event kills every other live branch of the
  instance, parked ones included.

`:waiting` is deliberately a status a token can be consumed and killed out of,
rather than one it can only leave through the event it was waiting for. A parked
branch has no job to cancel and no worker to interrupt, so if its own event were
the only exit, a terminate end event would complete an instance that still had a
branch waiting forever, and an interrupting boundary event — when the subset
grows one — would have nothing it could interrupt. Waking and pruning stay
separate actions for the same reason the statuses are separate: the audit log
records action names, and "woken by its event" and "killed by a terminate" are
not the same thing happening to a branch.

## Joins

A parallel join fires once, when no branch that could still reach it is left.
Each arriving token dies at the join and its arrival is recorded as a
`:node_entered` event with `"join" => "arrived"`. The join fires — one fresh
token past it, with an advance job of its own, and a `:node_completed` event
whose `"arrived_token_ids"` names the arrivals it used — once no live token
(`:active`, `:executing` or `:waiting`) stands anywhere it could still arrive
from:

* on any node with a path to the join that does not pass through the join
  itself, however many nodes back it is, including a token parked on a user
  task, a receive task, a timer or a call activity;
* on a boundary event of such a node, or on the node a boundary is attached to;
* at the join itself, with its own advance still to run;
* at another join upstream that is holding arrivals of its own.

When every incoming flow has had a branch arrive this is the BPMN parallel
join: one token per branch, and the node after the join runs once, after all of
them. Each firing uses only the arrivals it names, so a join inside a loop
starts each pass with nothing counted.

When an upstream exclusive gateway, or a boundary event, takes a branch
somewhere the join cannot be reached from, the join stops waiting for it — the
inclusive-join rule BPMN gives the inclusive gateway, which this engine has
always applied to a parallel join fed through an exclusive choice. A branch can
be taken away *after* its sibling has arrived, so every step that does not end
the instance asks the same question of each join holding arrivals, and an end
event asks it before deciding whether it was the last branch.

Each arrival is one step (see "Each step commits as one" below) under the
instance's row lock, so two branches finishing at the same moment are counted
one after the other: the join fires exactly once, and neither arrival misses
the other. A redelivered or retried arrival job finds its token already dead and
skips. An instance that is not `:running` — a `:failed` one waiting for
`AshBpmn.retry_instance/2` — never releases a join early: its failed branch
comes back on retry and arrives in the ordinary way.

### What the token past a join carries

Every branch has its own `routing`, the values promoted on the way. Past the join there
is one token, and each name is settled by itself, over the branches that arrived. A
branch that has no value for a name has no say about it.

| The branches' values for a name | Past the join |
| --- | --- |
| the same, as one promoted before the fork or on one branch only | kept |
| different, and one branch changed it since the fork | the changed value |
| different, and more than one branch changed it | null |

A null of the last kind is on record: the join's `:node_completed` event has
`"routing_conflicts"`, with each such name and the value of every branch that had one.
The process goes on, because a name nothing reads should not stop it. It does not take
the value of the branch that came last, which would make the way a process goes depend on
timing. Give two branches two names where both values matter.

A fork inside a branch that goes to the same join counts as part of that branch. The value
at the fork is found by following `parent_token_id`. A token past an earlier join, or past a
multi-instance activity, names no parent, so a difference with its value is null too, also
when only one branch changed it. The key of a multi-instance activity's element
(`routing.<as>`) ends at the join.

## Multi-instance activities

A service, send or business rule task, a user task and a call activity can each
run once per element of a list, all at the same time:

```xml
<bpmn2:multiInstanceLoopCharacteristics isSequential="false">
  <ash:collection from="subject.property_ids" as="property_id"/>
</bpmn2:multiInstanceLoopCharacteristics>
```

Every element gets its own token, with the element in `routing.<as>`, and its own
call, task or child process. What follows the activity runs once, after the last
element is done. Until then each element that ends consumes its token and records
a `:branch_completed` event with `"instances_remaining"`; the last one records
`:node_completed` with `"multi_instance" => "joined"`, and one token goes on
without the element in its routing. Two elements that end at the same moment are
counted one after the other.

An element is done when its work is, when its task is completed or expires, and
when its child process ends. One that failed is not: the instance is `:failed`,
the other elements may still finish, and `AshBpmn.retry_instance/2` runs the
failed one again before the activity is over.

After a multi-instance **user task**, `task.outcome` is the outcome every element
shares, and null when they differ, both on the task's own flows and at the next
gateway. Who answered last makes no difference. A task that expired counts as
`expired`, on the task's own flows and at a gateway after it, as for a single
task. Give the flow or gateway a default for the case where people
disagree. When nothing matches, the last completion is refused if all the
elements agree, as for a single task; if they differ, or the last one expired,
the instance fails at the task with the reason `"no_flow_selected"`.

A child process started for an element has the parent's subject. It is not told
which element it was started for.

Boundary events on a multi-instance activity are refused (see
[what it refuses](what-it-refuses.md)).

## Terminating an instance

An ordinary end event ends *its own branch*. Under a fork, the instance is only
finished when the last branch reaches one, and completing is idempotent about
that.

An end event carrying a `terminateEventDefinition` ends the *process*. Every
other live token of the instance — `:active`, `:executing` or `:waiting` — is
killed where it stands, whatever it was doing, and then the instance completes
with that end event's outcome. The kill is recorded as its own event carrying the
token ids and the node ids they died on, because "the instance completed" and
"four branches were cut off to make that happen" are different facts and an
auditor asks about the second one.

Killing the parked branches is the case that makes the construct work at all: a
branch waiting on an approval has no job to cancel and no worker to interrupt, so
a terminate that could not reach it would leave a token waiting forever on an
instance that had already finished — precisely the shape a terminate end event
exists to prevent.

The marker is read straight off the diagram at compile time and stored on the
node in the snapshot. That is deliberate: the difference between ending a branch
and ending a process has to be visible on the canvas an analyst signed off, not a
property of how the engine happened to run.

## Timers

Human tasks may declare timers, each an Oban job with `scheduled_at` and its id
recorded on the task row:

- **remind** — records a `:timer_fired` event and delivers a `:remind` notice
  through your `AshBpmn.TaskNotifier`.
- **escalate** — asks your resolver's `escalate/2` whom to add, adds them as
  candidates minus the task's exclusions, and delivers an `:escalated` notice
  (see "Escalation" in the assignment guide). With `signal="..."` it throws that
  signal instead.
- **expire** — force-completes the task with outcome `:expired` and advances the
  token so the graph's expiry path (often a rejection route) runs, then delivers
  an `:expired` notice when a notifier is configured.

  The task's own outgoing flows read `task.outcome = "expired"`, so route an
  expiry there. A gateway placed after the task reads the same, as it reads a
  person's answer: `= "expired"` and `!= "approved"` are true there, and `= null`
  is not. With no flow that matches and no default, the gateway fails as it would
  for any other value.

  A task whose own flows have none for the expiry, and no default, fails the
  instance at the task: the token is dead, the instance `:failed`, and an
  `:action_failed` event with the reason `"no_flow_selected"` names the task.
  `AshBpmn.retry_instance/2` asks again, with a new task and a new deadline.

  A condition on those flows that cannot be evaluated (it runs out of time, or
  answers with something that is not true or false) may be all right a moment
  later. The expiry is rolled back, the task stays open, and Oban asks again. When
  the last of its three attempts fails too, the expiry stands and the instance
  fails at the task, with an `:action_failed` event that carries the error, the
  number of attempts and the timer's key. `AshBpmn.retry_instance/2` asks again
  in the same way.

  Values promoted before the task (`routing.<name>`) are kept, as they are when a
  person completes it.

### Telling people

The engine decides who is told and when; your notifier decides how
(DESIGN.md §11.7):

```elixir
config :ash_bpmn, task_notifier: MyApp.Bpmn.Notices

defmodule MyApp.Bpmn.Notices do
  @behaviour AshBpmn.TaskNotifier

  @impl true
  def deliver(%AshBpmn.Notice{key: key, kind: kind, recipients: recipients}, _ctx) do
    # Send once per key: a retry hands you the same one.
    :ok
  end
end
```

A notice goes to the assignee when the task is claimed, otherwise to its
candidates, plus the people an escalation just added, always minus the task's
exclusions. `deliver/2` runs after the timer's writes commit; `{:error, _}` or a
raise retries the job with the same `key`, and the log records
`:notice_delivered` or, on the final attempt, `:notice_failed`. Nothing is
delivered for a task completed or cancelled before its timer fires.

A draft with a `remind` timer is refused at publish while no notifier is
configured, and one with an `escalate` timer (without `signal`) while the
resolver has no `escalate/2` or no notifier is configured. A
`RequireApproval` with `remind_in` or `escalate_in` is refused, the same way, when
it is requested. A definition published before that check still runs: its
timers write `:notice_undelivered` and emit
`[:ash_bpmn, :notice, :undelivered]` telemetry, so nobody being told is visible
rather than silent.

### When a timer fires

A timer's moment is one of (DESIGN.md §11.3):

```xml
<ash:timers>
  <ash:timer kind="remind" hours="12"/>
  <ash:timer kind="escalate" duration="PT36H"/>
  <ash:timer kind="remind" date="= subject.notice_at - duration(&quot;P2D&quot;)" ifPast="skip"/>
  <ash:timer kind="escalate" minutes="15" until="claimed"/>
  <ash:timer kind="expire" date="= subject.received_at + duration(&quot;P30D&quot;)"/>
</ash:timers>
```

- `minutes`, `hours`, `days`: a whole number, from task creation.
- `duration`: an ISO 8601 duration from task creation, or a FEEL expression
  (beginning `=`) returning a days-and-time duration.
- `date`: a FEEL expression returning a date and time with an offset. A literal
  date is refused.

An expression is evaluated **once, when the timer is armed** (for a user task,
when the task is created), against the same context a gateway condition reads at
that node: `subject` (only the paths the node declares in `ash:load`, loaded in
the instance's tenant), `routing`, `task.inserted_at`, and `task.due_at` when the
task's `ash:schedule` names a `due` (so a reminder can be
`= task.due_at - duration("P2D")`). The instant is then
written to the timer ledger and to Oban's `scheduled_at`, and from then on it is a
fact: a later change to the data moves nothing. BPMN's `timeDuration` and
`timeDate` on a catch event or a timer boundary take the same forms, evaluated
when the token parks.

Missing or ill-typed data is a **timer incident**, not a guess: the instance
fails at the node with a `:timer_unresolved` event, nothing is parked without its
deadline, and the job is not retried. Write a fallback into the expression if the
data may be missing. A moment already past fires at once, and its `:timer_fired`
event says `"late" => true` with the instant it was due; `ifPast="skip"` instead
records a `:timer_skipped` event and a ledger row cancelled with reason `:past`.

### Repeating reminders

A reminder and a non-interrupting timer boundary may repeat a bounded number of
times:

```xml
<ash:timer kind="remind" cycle="R3/PT24H"/>
<ash:timer kind="remind" cycle="= if subject.urgent then &quot;R6/PT4H&quot; else &quot;R2/P1D&quot;"/>
<bpmn2:timeCycle>R2/PT30M</bpmn2:timeCycle>  <!-- cancelActivity="false" -->
```

`R<n>/<duration>` repeats `n` times (at most 100), one duration apart, counting from when
the timer is armed. An expression may also return `R<n>/<date-time>/<duration>`, whose
first repetition is at that instant. The engine arms one repetition at a time, each with
its own ledger row and key (`.../1`, `.../2`, ...). The next repetition is armed in the
same step that fires the current one, and none is armed once the task or activity has
ended. Repetitions already past when they come to be armed (a start in the past, or a
firing that ran hours late) are not fired in a burst. They are skipped, one
`:timer_skipped` event counting them, and the next one still ahead is armed. A redelivered
firing does not arm a second copy of the next repetition: with the ledger, the firing's own
row says it already happened, and without it the copy is replaced by key.

### When the data changes

An armed instant does not move by itself. When a host changes the date a timer was computed
from, it calls `AshBpmn.reschedule_timers(subject, tenant: ...)` in the same transaction:

```elixir
def change(changeset, _opts, _context) do
  Ash.Changeset.after_action(changeset, fn _changeset, contract ->
    {:ok, _moved} = AshBpmn.reschedule_timers(contract)
    {:ok, contract}
  end)
end
```

Every timer whose moment is an expression and that is still armed, on the subject's
running instances, is evaluated again against the subject as it is now (a duration still
counts from when the timer was armed). A timer whose instant changed has its ledger row
cancelled `:rescheduled` and is armed again under the same key, so a host deduplicating
notices sees one firing. A new instant already past fires at once or follows
`ifPast="skip"`. Timers that have fired, literal timers and other tenants' instances are
not touched. Each instance with a moved timer gets one `:timers_rescheduled` event listing
every key with its old and new instant, and the call returns `{:ok, count}`. If a moment
no longer resolves, nothing on that instance moves and the call returns
`{:error, {:timer_unresolved, details}}`, so the host's change can fail instead of leaving
a reminder armed for a date that is gone. A subject that cannot be read moves nothing either,
and returns `{:error, %AshBpmn.SubjectUnreadable{}}`. Rescheduling reads the timer ledger, so it needs
`AshBpmn.Resources.TimerJob` installed; without it the call returns
`{:error, :timer_ledger_not_installed}`.

### What a firing carries

Every `:timer_fired` event (and the expiry's `:task_expired`) carries a stable
`key`: `<task or token id>/<node id>/<timer index>/<repetition>`, where the index
is the timer's position in `ash:timers` (0 for a catch event, the boundary's id
for a boundary). It is the same on every retry of a firing and is the key a host
deduplicates on; Oban delivers at least once, so a reader counts distinct keys.
It does not depend on the timer ledger being installed. When it is, the job also
carries its ledger row's id, and the row is recorded fired by that id.

### Start and completion deadlines

`until="claimed"` makes a timer a start deadline (WS-HumanTask's): it is
cancelled, with ledger reason `:claimed`, when somebody claims the task. The
default, `until="completed"`, runs until the task ends. This is what lets
"nobody has picked this up in fifteen minutes" escalate without also escalating a
task someone is working.

When a task completes, the engine cancels its outstanding timer jobs. This
bookkeeping is not optional in either direction: completing without cancelling
produces escalation emails for decided work, and expiring without advancing
produces a zombie token. If you add a completion path in a host extension,
cancel the timers. A timer that fires anyway for a completed or cancelled task,
or a start deadline for a claimed one, does nothing.

## Due and follow-up dates

A user task may declare when it is due and when someone should look at it
again (DESIGN.md §11.5):

```xml
<ash:taskConfig>
  <ash:schedule due="= subject.received_at + duration(&quot;P30D&quot;)" followUp="P21D"/>
  ...
</ash:taskConfig>
```

Each is an ISO 8601 duration counted from the task's creation (`P21D`, `PT4H`),
or, after a leading `=`, a FEEL expression that returns a date-time with an
offset. An expression reads `subject` (the paths the node declares in
`ash:load`), `routing`, and `task.inserted_at`; `followUp` can also read
`task.due_at`, so `followUp="= task.due_at - duration(&quot;P2D&quot;)"` works.
A duration literal refuses months and years, whose length is not fixed;
inside an expression they are FEEL's calendar arithmetic. A literal date is
refused, because a date typed into a diagram may be gone before the task
exists.

Both are evaluated once, when the task is created, and written to
`HumanTask.due_at` and `HumanTask.follow_up_at`. They trigger nothing by
themselves; timers do. A task with no `due` but an `expire` timer takes the
expire instant as its `due_at`, since that is its completion deadline. A due
date already in the past is recorded as it is: the task starts overdue, and
its `:task_created` event says `"overdue_on_creation" => true`.

A moment that cannot be resolved is an incident, never a guess. An
expression that returns `null`, a `date` with no time, a date-time with no
offset, a duration, or anything else that is not an instant fails the
instance at the task with a `:timer_unresolved` event naming the moment, the
expression and the reason, beside the usual `:action_failed`. It is not
retried, because the same data gives the same answer, and the task is not
created: nothing parks without its deadline. A modeller who wants a fallback
writes it in the expression:
`due="= if subject.notice_at != null then subject.notice_at else now() + duration(&quot;P30D&quot;)"`.

The `HumanTask` resource gives a board the reads it would otherwise write
twice: `:overdue` (open or claimed, `due_at` in the past, longest overdue
first), `:follow_up_due` (open or claimed, `follow_up_at` come, earliest
first), and the `overdue?` calculation. A task with no due date is in
neither read: nil means "no deadline", not "on time". A
`RequireApproval` change sets the same columns from `due_in` and
`follow_up_in`, and without `due_in` its `expire_in` instant is its due date.

## Timer catch events

An `intermediateCatchEvent` carrying a `timerEventDefinition` is a node whose
whole behaviour is to wait — a cool-off period, a notice period, a grace window
before the next step runs:

```xml
<bpmn2:intermediateCatchEvent id="CoolOff" name="Cool-off period">
  <bpmn2:timerEventDefinition>
    <bpmn2:timeDuration>P2D</bpmn2:timeDuration>
  </bpmn2:timerEventDefinition>
</bpmn2:intermediateCatchEvent>
```

The delay is an ISO 8601 duration read straight out of `bpmn:timeDuration`,
because that is what BPMN specifies and what every modelling tool already writes
there. An `ash:` attribute spelling the same thing — `hours="48"` — would mean a
diagram drawn in Camunda or bpmn.io carries a delay this compiler cannot see,
which is the one-artifact rule turned inside out. It is parsed at publish time,
so a duration nobody can read is a compile error naming the node rather than an
instance that parks at three in the morning and never wakes. A `timeDuration` or
`timeDate` may also be a FEEL expression beginning `=`, evaluated when the token
arrives (see [When a timer fires](#when-a-timer-fires)). `timeCycle` on a catch
event (a catch fires once; a cycle belongs on a non-interrupting boundary), a
literal `timeDate`, and months or years inside a duration literal are refused; see
[what it refuses](what-it-refuses.md#refused-at-compile-time).

When the token arrives, the advance job parks it as `:waiting` and inserts one
Oban job whose `scheduled_at` is *now* plus the duration. Now, not publish time:
computing the instant when the definition was compiled would make every instance
of a published version fire at the same moment.

Oban does the waiting, and that is the whole design. Holding the wake durably,
promoting it when it comes due and never before, retrying it if the node dies
mid-wake: all of that is `Oban.Stager` and a row in `oban_jobs`, and none of it
is reimplemented here. A fortnight-long wait is a database row, so it survives a
restart, a deploy, and the machine that scheduled it being replaced. An
in-memory timer is a wait a deploy silently cancels, and you find out on the
Thursday the process did not resume.

When the job runs it claims the token out of `:waiting`, records a
`:timer_fired` event and advances along the catch event's outgoing flow. One
flow: a catch event is a point on a path, not a decision, and a second flow out
of it is a gateway drawn without a gateway — put the box on the diagram, where
the routing is something an analyst can read. Losing that claim — a terminate
end event killed the branch, or the job is a redelivery of one that already ran —
ends the wake with no error. It is the ordinary way for a timer whose branch is
gone to finish, not a failure to retry.

## Each step commits as one

A node step -- a token through one node -- writes several rows: the token's own
transition, the tokens that replace it, the instance's status, the process
events, any tasks, candidates and timer ledger rows, and the Oban jobs that carry
the next steps. They commit as one transaction, so a crash between two of them
leaves none of them, and the token is exactly as its job claimed it.

The Oban jobs are inside that transaction because Oban inserts through the same
Ecto repo: a rollback drops them with everything else. That needs your Oban
instance to use the same repo as your BPMN resources. If it uses another, the
jobs commit on their own and a crash can leave a job for a step that rolled
back -- harmless, because the claim gate makes it skip, but no longer atomic.

What is not inside is the work the node does for you. A service task's action, a
business rule's decision, an `ash:call` run after the claim and before the step's
transaction opens, so a slow host call holds no database lock, and a rollback
never pretends to undo something your action already did.

Each step also takes its instance's row lock, so the steps of one instance
commit one at a time. That is what gives "am I the last branch?" one answer: an
end event asking whether any branch is still live, or a join asking whether any
branch can still reach it, sees every earlier step of the instance committed. Only the writes are
serialized; parallel branches still run their host work concurrently.

Starting an instance, completing a task, and the timer, boundary-timer and
catch-timer wakes are steps in the same sense. A wake's claim of a parked token
is inside its step, so a wake that fails leaves the token parked for the retry.

### If your writes take a lock of their own

Some hosts take a lock with every write: an audit log written in order takes the
tenant's lock, writes the event, and then the row. A step locks its instance
before it writes, so on such a host it would take the two the other way round.
One transaction holds the instance and wants your lock; another, which has
already written something, holds your lock and wants the instance; and Postgres
ends one of them with `40P01`.

Name the function that takes your lock, and the engine takes it first:

```elixir
config :ash_bpmn, host_lock: {MyApp.Audit, :lock!, []}
```

It is called as `MyApp.Audit.lock!(tenant)` in the engine's transaction, before
the engine locks anything: in every step, in a recurring start, in the trigger
sweep and a re-drive, and when a draft is discarded. It must take the same lock
your writes take and hold it until the transaction ends
(`pg_advisory_xact_lock`). Without the setting the engine takes no lock but its
own. See `AshBpmn.LockOrder`.

## Failure semantics

A service task error propagates the error to Oban, which retries with backoff up
to `max_attempts` (config, default 5). So does any failure while the step applies
its writes, since the rolled-back step has left nothing behind -- including a call
activity whose child process cannot be started (nothing published under its key,
say): the start is part of the call activity's step, so its token is handed back
rather than left waiting for a child that never existed, and on the last attempt
the instance fails with `:action_failed` naming the call activity and the reason.
That is a fault, not a business error, so an error boundary on the call activity
does not catch it. Before the last attempt, the worker hands the claim
back -- the token returns from `:executing` to `:active`, keeping its attempt
count -- so the retry can claim it again. On the last attempt, which is the
engine's `max_attempts` or the job's own Oban `max_attempts`, whichever comes
first, the worker kills the token, marks the instance `:failed`, records an
`:action_failed` event naming the node, the token, the attempts and the error,
and stops retrying. `AshBpmn.retry_instance/2` resumes the instance, reactivates
the tokens the engine gave up on with a fresh attempt budget, and re-enqueues
them — the operator's button after fixing the underlying problem. All of it
commits together: an instance is retried whole or not at all.

A retry keeps what people decided. A step straight after a human task, such as
the gateway that routes on `task.outcome`, is retried with the outcome the task
was completed with, so an approval is still an approval. Nobody is asked again.
The engine finds it through the token, which names the task's own token as its
parent. A token made by an earlier version names nothing, and is answered by its
first job for as long as Oban keeps it. When neither can say, the retry is
**refused**: `{:error, message}` names the step, and the instance, its tokens and
its jobs are as they were. It would otherwise go on as if nobody had decided,
down the gateway's default flow. Start a new instance instead.

It is also refused for an `:errored` instance, which ended by design, and when
the instance you pass was `:failed` as you read it and no longer is: somebody has
retried it already.

A node that dies mid-job leaves its token `:executing`, and only the retry of
that same job may take it back: once the claim is older than
`config :ash_bpmn, claim_timeout:` (seconds, default 300) it re-claims and runs
the node again, and until then it snoozes. A first attempt that finds the token
`:executing` is a duplicate of a job that is running now, and skips. Keep the
timeout longer than your slowest service task. A job whose token has moved on,
or was killed, skips rather than failing. A worker that outlives its claim --
a retry or the sweep took the token back and another job claimed it -- finds a
different attempt count when its step re-reads the token, writes nothing, and ends
`{:ok, :claim_lost}`: its host action may have run twice, but the token moves
once.

Human tasks never fail the instance by themselves: they wait. Expiry is the
declared alternative to waiting forever, and it is opt-in per task.

### When the subject cannot be read

A process that is about nothing has no subject, and neither has one whose record
was deleted, or is hidden by the resource's `:read` action: `subject` is null
there. A read that *fails* is not that answer. A refused query, a connection that
was not to be had, a calculation or preparation that raised and a module that no
longer exists all raise `AshBpmn.SubjectUnreadable`, which names the record and
the cause, and each step treats it as a failure of its own:

| Step | What happens |
| --- | --- |
| Entering a node, whatever its type | Retried like any failed node. After the last attempt the instance fails at the node, with the error on its `:action_failed` event. |
| `complete_task/2`, `decide/2` | `{:error, %AshBpmn.SubjectUnreadable{}}`. The task is as it was. |
| A task that expires | The timer's job is retried. After the last attempt the expiry stands and the instance fails at the task. |
| An escalation | `:escalation_failed` is recorded and the job retried. The resolver is not asked. |
| `start_instance/2` of a recurring process | `{:error, %AshBpmn.SubjectUnreadable{}}`. Nothing starts and nothing is superseded. |
| `reschedule_timers/2` | `{:error, %AshBpmn.SubjectUnreadable{}}`. No timer of that instance moves. |
| A conditional catch, when its record changes | The token stays parked, and a `:condition_null` event says why, with reason `"subject_unreadable"`. That change is not delivered again: the next one asks. |

An instance that failed this way is resumed with `AshBpmn.retry_instance/2` once
the record can be read. A path in `ash:load` that the resource cannot load does not
count: only that path is left out. An ordinary attribute is one, and needs no
declaring.

### Business errors

A business error is an answer, not a fault, and is never retried. A callee
throws one by name — an `ActionInvoker` returns
`{:error, {:bpmn_error, code, details}}`, an `ash:call` callable returns an
`AshBpmn.BpmnError` — and a called child throws one by reaching an error end
event. An error boundary on the task (or on the call activity) whose
`bpmn:error` has that `errorCode` catches it: the task's token is consumed, an
`:activity_interrupted` event on the boundary records the code, the `errorRef`
and the bounded details (and the child instance, for a call activity), and the
process leaves by the boundary's flow. Nothing catching it is an unhandled
error: the instance fails at the task on the first attempt, with an
`:action_failed` event whose reason is `"unhandled_error"` and which names the
code. `AshBpmn.retry_instance!/1` asks again, under the same invocation key,
once the answer can be different.

## Watching an instance run

`AshBpmn.Web.ViewerLive` renders an instance against the graph it pinned, with
its live tokens marked on the diagram:

![The instance viewer showing a running instance parked on two parallel reviews](../assets/viewer-running.png)

Everything on the right is a row in Postgres, not a reconstruction: the token
table is the branch state (`consumed` for the path already taken, `waiting` for
the two parallel reviews this instance is parked on), the task table is the
human work those tokens parked at, and the event list is the audit trail in
reverse order. Nothing here is derived from an in-memory process.

The same view of a finished instance is the audit trail an approver's manager
actually gets asked for:

![The viewer showing a completed instance with every token consumed](../assets/viewer.png)

Every token is `consumed`, and the event list reads end to end: started, routed
at the gateway, task created, claimed, completed, the action invoked, instance
completed. Because the viewer renders the *pinned* version, this is what the
instance executed, not what the process looks like today.

The nodes an instance is currently on are marked with the `ash-bpmn-highlight`
class, styled by `priv/js/ash_bpmn.css` — which the hook imports, so you get it
by importing the hook.

## The reconciliation sweep

`AshBpmn.Runtime.SweepWorker` is a plain Oban worker you may put on a cron
schedule:

```elixir
{Oban.Plugins.Cron,
 crontab: [{"*/5 * * * *", AshBpmn.Runtime.SweepWorker, queue: :bpmn}]}
```

It finds running instances whose active tokens have no live job — cancelled by
hand, or discarded before the step was claimed — and re-enqueues their advances.
The sweep is a safety net, not the primary driver; the engine is push-based, and
the sweep exists so "stuck instance" is a detected condition rather than a
support ticket.

A step that still has a job is left alone, however often the sweep runs: queued,
snoozed, waiting for a retry or running. So is a token that became active less
than a minute ago. The sweep asks again under the instance's lock before it
enqueues anything, so a step that moves meanwhile, or a second sweep, makes it a
no-op. What it hands on it records as `:sweep_recovered` with `"problem" =>
"lost_job"`.

It also recovers `:executing` tokens whose claim is older than `claim_timeout`
and whose job is gone: the worker died mid-node and nothing is left to hand the
claim back. It records `"problem" => "stale_claim"` and re-enqueues the advance,
in one step. The attempt count is kept, so a node that kills its worker every
time is recovered until it runs out of `max_attempts` and then fails its instance
like any other exhausted node. While the job is live the job does this itself.
Run Oban's `Lifeline`: it is what puts a dead node's jobs back. Without it, a job
left `executing` is believed for an hour, or `claim_timeout` if that is longer,
because the sweep cannot tell a slow worker from a dead one by looking.

A step after a human task is handed on with the outcome that was decided. When
nothing says what it was any more — a token made by an earlier version, whose job
Oban has pruned — the step is reported once with `"problem" => "outcome_unknown"`
and left for a person, because a gateway without the outcome takes its default
flow.

A step that cannot be handed on is logged and does not stop the others; the
sweep's job then ends in an error saying how many there were, and the next tick
tries them again.

It leaves `:waiting` tokens alone. A parked token is not missing a job — it
correctly has none — so re-enqueuing an advance for it would push a branch past an approval nobody has given or a date that has
not arrived. That distinction is only available to the sweep because parking has
its own status; back when parked tokens sat in `:executing`, the sweep could not
tell a lost job from a patient one and so recovered neither.

## Testing the engine

`config :ash_bpmn, oban_testing: :inline` swaps the Oban boundary for a
deterministic shim: advance jobs execute synchronously at insert -- or, when
inserted by a step, as soon as that step commits, which is when a real Oban job
would become runnable -- timers are stored and never self-fire — tests fire them explicitly via
`AshBpmn.Runtime.Oban.TestJobs.fire!/2`. There is no clock, no polling, and no
sleep in the engine's test suite, and your host tests get the same determinism.

## Cancellation

`AshBpmn.cancel_instance/2` marks the instance `:cancelled`, kills its live
tokens, cancels its open human tasks and their clocks, and does the same to every
running instance its call activities started, all the way down the call tree. It
is one step under the instance's lock: all of it commits, or none of it does. Pass
the person as `actor:` and say why with `reason:`; each `:instance_cancelled`
event records `"cancelled_by_id"` and `"reason"`, and a descendant's also records
`"cascaded_from_instance_id"`. An instance that is not `:running` is refused and
nothing changes.

```elixir
AshBpmn.cancel_instance(instance, actor: current_user, reason: "withdrawn by the clinic")
```

Cancelling does not compensate completed work; compensation is something this
library deliberately does not ship (see [what it refuses](what-it-refuses.md)).
