<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Assignment and maker-checker

"Who has to approve this?" looks like an authorization question and is actually a
*work distribution* question, and treating it as authorization is where most
workflow systems tie themselves in knots. This page is ash_bpmn's answer, and the
reasoning behind it.

## Candidates are rows

When a human task (or a standalone approval) is created, the engine asks your
`AshBpmn.AssignmentResolver` to turn the declared candidate clauses into a set of
principals, and writes them as `TaskCandidate` rows — one per user or team —
before anyone sees the task. Three consequences, each of which solves a named
problem:

**The task list is one indexed query.** "My tasks" joins tasks to candidates on
the actor's principal ids (their user id plus their team ids). No policy
evaluation per row, no per-request org-chart traversal. The host's precomputed
actor context — the thing that makes the rest of its authorization cheap — stays
exactly as cheap as it was before processes existed.

**Assignment inverts an authorization model, once.** An actor context answers
"what can this actor reach?" — forward-only by design. "Who may act on this
task?" is the inverse question, and answering it per task-list render is the
per-row query cost the forward-only design exists to avoid. Materializing at
creation pays for the inversion once per task instead of once per render.

**The candidate display is real.** Because the set exists as data, "these five
people can claim this" is a query — not an estimate a support engineer gives
with hedging words.

`AshBpmn.my_tasks/2` is that query (user ids against `:user` rows, team ids
against `:team` rows), and the generated `HumanTask` read `:awaiting_actor` is
the same join run as the person; see
[presenting tasks to people](#presenting-tasks-to-people).

## Maker-checker without a deny rule

Segregation of duties — the person who raised the request may not approve it —
is inherently subtractive: *everyone in the candidate set, except the requester.*

In an additive authorization model (grants union; no `forbid_if`; order
independence), a subtraction is a structural violation: one deny rule
reintroduces order-dependence and quietly makes every other grant conditional on
where the deny sits. So ash_bpmn never subtracts during policy evaluation. It
subtracts during **data construction**: the exclusion list is applied to the
candidate set *before the rows are written*, and the policy guarding "claim this
task" remains a pure grant — is the actor in the candidate rows?

The same principle runs through both layers: `excluding:` on
`RequireApproval`, `<ash:exclusion who="..."/>` on a user task. The subtraction
happens exactly once, at resolution, in the one place subtraction is allowed.

**The task keeps what was subtracted.** Removing the requester's row is not
enough once team rows can be claimed: the requester may belong to a candidate
team, and the team's row says nothing about who is in it. So the task also
records the ids the subtraction removed, as `excluded_principal_ids`, and the
engine treats a person as excluded when their own id or any of their team ids
is among them. A team member who raised the request can neither claim it,
complete it nor be handed it by delegation. This is still the subtraction made
at resolution, written down with the task; no policy carries a deny rule.
A task created before the column existed has `[]` there and relies on its
rows alone.

## One resolver, both layers

A resolver receives the same normalized, string-keyed maps whichever layer asked:

```elixir
# from <ash:candidate kind="manager_of" of="subject.created_by_id"/>
# and from candidates: [{:manager_of, "subject.created_by_id"}]
%{"kind" => "manager_of", "of" => "subject.created_by_id"}

# from <ash:exclusion who="subject.created_by_id"/>
# and from excluding: ["subject.created_by_id"]
%{"who" => "subject.created_by_id"}
```

`AshBpmn.Changes.RequireApproval` runs its options through
`AshBpmn.AssignmentResolver.normalize_candidate_spec/1` and
`normalize_exclusion_spec/1` first, so the diagram layer and the approval layer
cannot drift into two different shapes that a host has to handle separately.

Normalization converts shape only. The values are passed through verbatim,
because `of` is not always a subject path — `kind="team" of="security"` is a
perfectly good clause — and a library that rewrote those strings would be
deciding what a clause means. Write the same spelling in the diagram and in the
change options, and one resolver clause serves both.

## A subject field is checked at publish

The `who` values are passed to the resolver verbatim, but a `subject.<field>`
exclusion is also checked where a process meets its subject's resource.

- A subscription is checked when its subject is the record it matched
  (`subject_of` is `event.record_id`, the default).
- A definition is checked against the subscriptions that start it.

Either publish is refused when an exclusion names a field that none of the
process's known subject resources has. The error names the task, the clause, the
field and the resources. One process may serve several kinds of subject and list
the fields of each, so a field that only some of them lack is accepted. With no
subject resource known, nothing is checked. `AshBpmn.Compiler.SubjectFields`
does the check.

## A decision names who decides

A user task in a diagram also hands the resolver the token's `routing`: the
scalars earlier nodes promoted. That is how a decision says who approves,
without the rule being copied into the diagram. A business rule task promotes
its answer and the user task's clauses read it:

```xml
<ash:candidate kind="role" of="routing.approver_role"/>
<ash:exclusion who="routing.requested_by_id"/>
```

The engine passes the routing and reads neither clause. What
`of="routing.approver_role"` means is still your resolver's, exactly as
`of="subject.created_by_id"` is. A routing value is a scalar the diagram
declared, never business data, and a standalone `RequireApproval` gate has no
token and so no `routing`.

## Resolution and re-checking

Your resolver interprets those opaque specs against a live org chart. The rows
it produces are an **index**, not the authority:

- **Claim re-checks candidacy.** Claiming a task requires a candidate row for
  the actor (a `:user` row) or for one of their teams (a `:team` row), and the
  actor must not be excluded. The rows are what makes that check one indexed
  query. The engine learns an actor's teams from your resolver's optional
  `team_ids/2` callback, or from a `:team_ids` list on the actor:

  ```elixir
  @impl true
  def team_ids(%{id: user_id}, %{tenant: tenant}), do: MyApp.Teams.ids_for(user_id, tenant)
  ```
- **Staleness is visible, not silent.** A Monday candidate set does not know
  about Tuesday's reorganisation. The claim path treats the rows as truth; the
  host may re-materialize a task's candidates at any time (destroy + recreate
  the rows, which the set-shaped resource makes natural), and a discrepancy
  between rows and the resolver's rule is exactly the kind of thing a re-check
  should surface rather than smooth over.
- **A host may be asked again**, at each act on a task, whether the person
  still qualifies: the next section.

## Asking again at each act

A resolver that implements the optional `still_candidate/2` is asked when
somebody claims, completes or decides a task, and about both people when a task
is delegated. Say what made each person a candidate when you resolve them, and
the engine keeps it on the candidate row and hands it back:

```elixir
@impl true
def candidates(specs, ctx) do
  {:ok,
   Enum.flat_map(specs, fn
     %{"kind" => "role", "of" => role} ->
       for id <- MyApp.Roles.holders(role, ctx.tenant),
           do: %{type: :user, id: id, basis: %{"kind" => "role", "role" => role}}

     %{"kind" => "user", "of" => id} ->
       [%{type: :user, id: id, basis: %{"kind" => "user"}}]
   end)}
end

@impl true
def still_candidate(%{principal: %{id: id}, candidates: candidates}, ctx) do
  still? =
    Enum.any?(candidates, fn candidate ->
      Enum.any?(candidate.basis || [], fn
        %{"kind" => "user"} -> true
        # Reads the assignment `FOR SHARE`, so it cannot end before the act commits.
        %{"kind" => "role", "role" => role} -> MyApp.Roles.holds_locked?(id, role, ctx.tenant)
        _ -> false
      end)
    end)

  if still?, do: :ok, else: {:error, "they no longer hold the role this task is for"}
end
```

Only `:ok` lets the act through. `{:error, reason}` refuses it with an
`ArgumentError` that carries the reason, and nothing is written. A callback that
fails (it raises, exits, or returns an exception or an undeclared term) says
nothing about the person: nothing is written either, and the act returns
`AshBpmn.CandidateUnchecked`, "could not be checked; try again", with the error
in its `:reason`. A resolver without the callback is not asked.

The question is put inside the act's transaction, after the engine's locks, so
the answer and the write commit together. Read the rows your answer rests on
with a share lock.

Everything that takes those locks has to take them in one order, or Postgres
ends one of two transactions that meet (`40P01`). If you configured a
`:host_lock` (`AshBpmn.LockOrder`), it comes first, then the engine's rows, then
yours. So an action that ends an assignment takes the host lock before it writes
the row, and does not act on a task in the same transaction.

Keep the callback quick: a few indexed reads, and no call to another service. It
runs while the act holds the instance's lock and your host lock, and everybody
else who writes in the tenant waits for it.

A candidate can rest on several things: two clauses that name one person, or an
escalation that names somebody who is a candidate already. The row keeps the
basis of each, and any one that still holds is enough.

`basis` is nil on rows written before you gave one, and the engine does not
fill it in. Each candidate also has a `:source` (`:clause`, `:fallback` or
`:escalation`), and the context has the step's `:candidate_specs` beside what
`candidates/2` got (`:subject`, `:decisions`, `:routing`, `:tenant`,
`:instance`). So you can resolve an old row's clauses again with
`candidates(ctx.candidate_specs, ctx)`, or answer `:ok` and let the tasks that
were already running finish as they began. The example above refuses a row
without a basis, and that includes a `TaskCandidate` row you write by hand: give
it one. `AshBpmn.AssignmentResolver` lists everything the callback is given.

`:awaiting_actor` still reads the rows alone: a board can show a task whose
claim is then refused. Show the message.

### A task nobody can decide any more

The engine leaves it as it is, open or claimed. It does not guess a new
assignee, and it does not cancel the task. Its timers keep running, so an
escalation still adds people and an expiry still ends it. To move it on:

- `AshBpmn.still_candidate/3` asks the same question without acting, so a page can
  say that whoever holds a task can no longer finish it.
- `AshBpmn.release_task/2` opens a claimed task again, without asking its
  holder, and records a `:task_released` event with who held it, who released
  it and the `reason:`. It does not check who may release: call it from an
  action of yours that only those who may reassign work can run.
- Write a `TaskCandidate` row, with a basis, for somebody who does qualify. The
  rows are written when the task is created, so somebody given the role later is
  on none.
- `AshBpmn.withdraw_task/2` ends a standalone task, and
  `AshBpmn.cancel_instance/2` a process.

## A second review that leaves out the first reviewer

The resolver's context carries `:decisions`: for each task already completed in
this instance, keyed by node id, its `decided_by_id`, `outcome` and `task_id`
(the latest, if a node was decided more than once). The engine reads it once,
when the task is created, never in a policy. A resolver can then answer an
exclusion that names an earlier decider:

```xml
<ash:exclusion who="decided_by:Review_1"/>
```

```elixir
@impl true
def exclusions(specs, ctx) do
  {:ok,
   Enum.flat_map(specs, fn
     %{"who" => "decided_by:" <> node_id} ->
       ctx.decisions |> Map.get(node_id, %{}) |> Map.get(:decided_by_id) |> List.wrap()

     spec ->
       resolve_exclusion(spec, ctx)
   end)}
end
```

So "an unsure reviewer's case goes to a senior reviewer" is a second user task
whose exclusions name the first, and the first reviewer can never claim it,
through a team either. The `who` value stays opaque to the engine; `decided_by:`
is a spelling your resolver chooses. The context also carries `:tenant`, the
tenant to resolve in. A `RequireApproval` change hands the resolver the same
keys, with `decisions: %{}`.

## Delegation with accountability

Delegation (`AshBpmn.delegate_task!/2`) reassigns a claimed task to the
delegate, recording `delegated_from_id` on the task and a `:task_delegated`
event naming both parties. Only the person holding the task may delegate it,
and the delegate must be one of its candidates: a `:user` delegate needs a
candidate row for them or one of their teams, a `:team` delegate a `:team` row
for that team, and an excluded delegate is refused either way. Delegation
writes no candidate row, because the delegate becomes the assignee and an
assignee completes the task without a further candidacy check; delegating to
anyone else would be a way around the candidate set. The audit distinction is
the one your event log already draws elsewhere: the delegate *acted*; the
delegator is *accountable*. Out-of-office and workload rebalancing therefore
cost nothing structural (a row and an event), and the process event log
reconstructs who decided, through whom, on whose behalf.

## Presenting tasks to people

ash_bpmn ships no task list screen. A human task is a row on your own
`HumanTask` resource, so your application presents it the way it presents
every other record: in its own layout, under its own policies, as the person
looking at it. ash_bpmn gives you the rows, a candidacy read, and the
operations: `AshBpmn.claim_task/2`, `complete_task/2` and `delegate_task/2`,
which check who is acting, write the process events and move the token.

Both reference hosts present tasks as an [ash_a2ui](https://github.com/lukegalea/ash_a2ui)
board over their `HumanTask`. ash_bpmn does not depend on ash_a2ui; any UI
that can run an Ash action as the signed-in person will do. The shape is the
same either way.

**Lanes come from the candidacy read.** The generated `HumanTask` has a read
action, `:awaiting_actor`, that returns what the person may act on: open tasks
with a candidate row for them or one of their teams, and claimed tasks they
hold (assigned to them, or to one of their teams). Neither includes a task
that excludes them. With nobody acting it reads nothing rather than
everything. The narrowing is a filter on the query, so a lane total from
`Ash.count/2`, `Ash.aggregate/3` or a page with `count: true` on an
`:awaiting_actor` query counts the same tasks the read returns. The read
paginates (offset or keyset, not required). The filter uses the actor the
query runs as, so a query built without one and read or counted with one still
narrows. The board's lanes are the task's `status`.

Two limits. A relationship aggregate that names the read, such as
`count :awaiting, :tasks, read_action: :awaiting_actor`, does not narrow: Ash
does not run a read action's preparations for a relationship aggregate, so it
counts tasks that do not await the person. Count the lane on an
`:awaiting_actor` query instead. And the resolver's `team_ids/2` runs each
time Ash builds the filter, several times per read or count, so keep it cheap
(work the person's teams out once per request and return them from the actor).

```elixir
MyApp.Bpmn.HumanTask
|> Ash.Query.for_read(:awaiting_actor)
|> Ash.Query.sort(inserted_at: :asc)
|> Ash.read!(actor: current_user)

# A lane total: the same tasks, counted.
MyApp.Bpmn.HumanTask
|> Ash.Query.for_read(:awaiting_actor)
|> Ash.Query.filter(status == :open)
|> Ash.count!(actor: current_user)
```

The candidate rows are matched with an `exists` over your `TaskCandidate`
that is not authorized: your `TaskCandidate` read policies do not apply to it.
It only decides which tasks come back, matched on the task and the person's
own ids, and returns no candidate row. Your `HumanTask` read policies apply to
the read as usual. Pass `task_candidate: MyApp.Bpmn.TaskCandidate` to the `HumanTask` macro
to get a `has_many :candidates` relationship as well (leave it out if your
resource already declares one). For an outcome picker, load the `:outcomes`
calculation: the outcomes the task's BPMN step declares, read from the
definition its instance pinned. It is `nil` for a standalone approval, whose
outcomes are not stored on the task.

**Claim, complete and delegate are row actions run as the person.** Make each
one a generic action on your `HumanTask` that reads the task as the actor and
then calls the engine function with `actor:` (and `tenant:` on a tenant-scoped
install). Pass the person doing it, never a service account: the engine
checks who may act against the `actor:` you give it, and the process event
log records that actor as the person who claimed, decided or delegated.

**Do not let people run `HumanTask`'s `:claim`, `:complete` or `:delegate`
actions themselves.** Those actions take the assignee and the decider as plain
inputs and check nobody; the checks below are in the engine functions. They
refuse any caller but the engine, whatever your policies say, so a policy such
as `policy action_type(:update)` cannot open them to people by accident. Grant
people your own generic actions instead. `:force_complete` writes an outcome
with no decider and checks nobody either; it is left open for an
administrator's override, so authorize it for administrators only.

**What the engine checks.** Each function refuses with an `ArgumentError`
(returned as `{:error, exception}`) and writes nothing when:

- **Claim:** the actor is not a candidate (a `:user` row for them or a `:team`
  row for one of their teams), or the task excludes them.
- **Complete:** the task is open and the actor is not a candidate (a
  candidate's completion claims it on the way, with its event), or the task is
  claimed and the actor does not hold it.
- **Delegate:** the actor does not hold the task, or the delegate is not a
  candidate, or the task excludes the delegate.
- **Any of them:** your resolver implements `still_candidate/2` and does not
  answer `:ok` for the person, or for a delegation either of the two.

A claim is also guarded in the database: its UPDATE matches only a row that is
still `:open`, so of two people claiming at once exactly one wins and the other
gets an error, and the claim and its `:task_claimed` event commit together.
Completion and delegation of a claimed task are guarded the same way, on
`:claimed` and on the holder the engine checked, so a completion that races a
delegation is refused once the task has passed to someone else.

What stays yours: whether the person may see the task at all (your read
policies), how a delegate is named and found (an email they typed, a picker),
and any check of your own, such as refusing to delegate to someone who cannot
read the task.

Worked examples, both public. Both were written before the engine made these
checks, so each makes them itself as well:

- **ash_enterprise**: [`AshEnterpriseWeb.A2ui.TaskBoardUI`](https://github.com/lukegalea/ash_enterprise/blob/main/lib/ash_enterprise_web/a2ui/task_board_ui.ex),
  a board over `HumanTask.awaiting_me` with team candidacy. Its row actions
  run [`AshEnterprise.Bpmn.Actions.WorkTask`](https://github.com/lukegalea/ash_enterprise/blob/main/lib/ash_enterprise/bpmn/actions/work_task.ex).
- **clinic-demo**: [`ClinicDemoWeb.A2ui.WorklistUI`](https://github.com/lukegalea/clinic-demo/blob/main/lib/clinic_demo_web/a2ui/worklist_ui.ex),
  a board over a `:worklist` read
  ([`ClinicDemo.Visits.Preparations.Worklist`](https://github.com/lukegalea/clinic-demo/blob/main/lib/clinic_demo/visits/preparations/worklist.ex)).
  Its row actions run
  [`ClinicDemo.Visits.TaskDesk`](https://github.com/lukegalea/clinic-demo/blob/main/lib/clinic_demo/visits/task_desk.ex).

## Escalation

An `escalate` timer asks the resolver's `escalate/2` whom to add, and the
engine adds them (DESIGN.md §11.6). The library still refuses to know what an
escalation means in your organization (the manager? the on-call? the BU head?);
it owns the durable trigger, the exclusions, the audit event and the notice.

```elixir
@impl true
def escalate(_task, %{tenant: tenant, subject: subject}),
  do: {:ok, MyApp.Org.managers_of(subject.created_by_id, tenant)}
```

The context carries `:tenant` (resolve only in it), `:instance`, `:subject`
(loaded with the node's `ash:load`, as a gateway there sees it; for a
standalone approval, the approval's subject), `:task`, `:candidates` (the task's
current candidate principals), `:exclusions` (its `excluded_principal_ids`),
`:timer` (`kind`, `index`, `repetition` and `key`,
`"<task id>/<node id>/<timer index>/<repetition>"`, the same on every retry of a
firing) and `:actor`.

What the engine does with the answer:

- It subtracts the task's exclusions, and records the ids it refused. An
  escalation can never hand a task to someone maker-checker excluded, and an
  excluded member of a team it adds still cannot claim.
- It adds the rest as candidates, in the task's tenant. It never removes a
  candidate or the assignee: an escalation widens who may act.
- It records `:task_escalated`, then delivers an `:escalated` notice through
  the configured `AshBpmn.TaskNotifier`.
- `{:ok, []}`, or an answer the exclusions empty, records
  `:escalation_reached_nobody` and is not retried.
- `{:error, _}`, a raise, or any other answer (including the old bare `:ok`)
  records `:escalation_failed` and is retried. A retry of the same firing adds
  no candidate twice.
