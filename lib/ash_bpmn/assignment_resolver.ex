# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.AssignmentResolver do
  @moduledoc """
  Behaviour for resolving task candidates and exclusions.

  The host application implements this to translate opaque candidate specs —
  from a diagram's `ash:taskConfig` or from a `RequireApproval` change — into
  concrete principal ids. The engine passes a context map with `:subject`,
  `:actor`, `:instance`, `:task`, `:assigns`, `:tenant` (the tenant to resolve
  in), `:decisions` and, for a diagram's user task, `:routing`.

  `:decisions` maps the node id of each task already completed in the instance
  to `%{decided_by_id: id, outcome: outcome, task_id: id}` (the latest, for a
  node decided more than once), read once when the task is created. It lets an
  exclusion name an earlier decider (`<ash:exclusion who="decided_by:Review_1"/>`,
  a spelling the resolver chooses), so a second review can leave out whoever
  made the first. A standalone approval passes `%{}`.

  `:routing` is the scalars the token carries, which earlier nodes promoted. It
  is how a decision names who decides. A business rule task promotes its answer
  (a role, the person who asked), and a clause reads it, so the rule stays in
  the decision rather than being copied into the diagram:

      <ash:candidate kind="role" of="routing.approver_role"/>
      <ash:exclusion who="routing.requested_by_id"/>

  What `of` and `who` mean is still the resolver's: the engine hands it the
  token's routing and does not read the clause. Like every other value on a
  token, a routing value is a scalar the diagram declared, never business
  data. A standalone approval (`AshBpmn.Changes.RequireApproval`) has no token,
  so its context has no `:routing`.

  ## One spec shape

  Both callers hand the resolver the **same** normalized, string-keyed maps, so
  a resolver is written once:

      # candidate spec
      %{"kind" => "manager_of", "of" => "subject.created_by_id"}

      # exclusion spec
      %{"who" => "subject.created_by_id"}

  A diagram produces those directly (`<ash:candidate kind="manager_of"
  of="subject.created_by_id"/>`). `AshBpmn.Changes.RequireApproval` accepts the
  friendlier Elixir forms — `{:manager_of, "subject.created_by_id"}` for a
  candidate, `"subject.created_by_id"` for an exclusion — and normalizes them
  through `normalize_candidate_spec/1` and `normalize_exclusion_spec/1` before
  calling you.

  Normalization converts the *shape* and nothing else. The values stay opaque
  and verbatim: `"manager_of"` means whatever your resolver decides it means,
  and `"of"` is not assumed to be a subject path — `kind="team" of="security"`
  is just as valid. The library refuses to know what a manager is, so it also
  refuses to rewrite the string that names one. Write the same spelling in the
  diagram and in the change options and one resolver clause serves both.

  ## Callbacks

    * `candidates/2` — resolve specs into principal records.
    * `exclusions/2` — resolve exclusion specs into principal ids to remove.
    * `escalate/2` — (optional) whom an escalation adds. See "Escalation"
      below. Optional because a host whose diagrams declare no escalation needs
      none; a draft with an escalate timer is refused at publish without it.
    * `team_ids/2` — (optional) the teams a person acts for, so a `:team`
      candidate row is matched. See "Team candidates" below.
    * `no_eligible_candidate/2` — (optional) who gets a task when its
      candidates, minus its exclusions, leave nobody. See "A task nobody can
      act on" below.
    * `still_candidate/2` — (optional) whether a person still qualifies, asked
      at each act on a task. See "Asking again at each act" below.

  ## Escalation

  An `escalate` timer without `signal` asks `escalate/2` whom to add:

      @impl true
      def escalate(_task, %{tenant: tenant, subject: subject}),
        do: {:ok, MyApp.Org.managers_of(subject.created_by_id, tenant)}

  Return `{:ok, principals}` or `{:error, reason}`. The context carries
  `:tenant` (resolve only in it), `:instance`, `:subject` (loaded with the
  node's `ash:load`), `:task`, `:candidates` (the task's current candidate
  principals), `:exclusions` (`task.excluded_principal_ids`), `:timer`
  (`kind`, `index`, `repetition` and `key`, the same on every retry of one
  firing) and `:actor`.

  The engine, not the host (DESIGN.md §11.6):

    1. subtracts the task's exclusions from the answer, so an escalation never
       hands a task to someone maker-checker excluded;
    2. writes the rest as new candidate rows in the task's tenant, and never
       removes a candidate or the assignee: an escalation widens who may act;
    3. records `:task_escalated` (the added ids, and the ids refused as
       excluded), then delivers an `:escalated` notice through the configured
       `AshBpmn.TaskNotifier` to the assignee or the candidates, plus the
       people just added;
    4. treats `{:ok, []}`, or an answer the exclusions empty, as an escalation
       that reached nobody: an `:escalation_reached_nobody` event, not retried.

  `{:error, _}`, a raise or any other shape (the old contract's bare `:ok`
  included) is `:escalation_failed`, and the job is retried. A retry of the same
  firing adds no rows twice. When a team is added, its members the task
  excludes still can never act: the candidacy check subtracts excluded ids from
  team membership at claim time.

  ## A task nobody can act on

  A task whose candidates are all excluded is written with no candidate rows,
  and nobody can ever claim or complete it. Without this callback that is what
  happens, silently: the engine cannot tell an empty set the modeller meant
  from one the organization's shape produced (the only administrator granted
  the role a review is about, and excluding the granter leaves nobody).

  A host that implements `no_eligible_candidate/2` is told, at task creation:

      @impl true
      def no_eligible_candidate(_info, ctx),
        do: candidates([%{"kind" => "role", "of" => "Operator"}], ctx)

  `info` carries `:node_id`, `:candidate_specs` and `:exclusion_specs` (as the
  other callbacks receive them), `:candidates` (what `candidates/2` resolved,
  before the exclusions) and `:exclusions` (the excluded ids). Return the
  fallback principals, `{:ok, []}` for none, or `{:error, reason}`.

  The engine subtracts the exclusions from the fallback again, so a fallback
  can widen who may act but never hands the task to someone the diagram
  excluded. It writes the task with what remains and records a
  `:no_eligible_candidate` process event carrying the task id, how many
  candidates there were, the excluded ids, how many fallback principals remain
  and whether the task was escalated, so a host can raise a finding from it in
  the same transaction. A fallback that errors or raises is recorded on that
  event and the task is written with nobody: the escalation failing must not
  stop the task from existing.

  A host that does not implement the callback sees no change.

  ## Team candidates

  A resolver may answer a clause with `%{type: :team, id: team_id}`, and the
  engine writes it as a `:team` candidate row. To match that row when someone
  claims, completes or delegates, or in the `HumanTask` candidacy read, the
  engine has to know which teams the person is in. It asks `team_ids/2`:

      @impl true
      def team_ids(%{id: user_id}, %{tenant: tenant}), do: MyApp.Teams.ids_for(user_id, tenant)

  The first argument is the actor (or, when checking a delegate, the
  `to_principal` map the caller passed). Without the callback the engine reads
  a `:team_ids` list off that map, and anything else counts as no teams.

  ## Asking again at each act

  A host may be asked again, at each act on a task, whether the person still
  qualifies. It implements `still_candidate/2`:

      @impl true
      def still_candidate(%{principal: %{type: :user, id: user_id}, candidates: candidates}, ctx) do
        if Enum.any?(candidates, &MyApp.Roles.still_holds?(user_id, &1, ctx)),
          do: :ok,
          else: {:error, "they no longer hold the role this task is for"}
      end

  It is asked after the engine's own check has passed, so it can refuse and
  never admit. `candidacy` carries:

    * `:act` — `:claim`, `:complete` (a completion or a decision, of an open or
      a claimed task), `:delegate` (the holder handing the task over) or
      `:receive` (the delegate taking it). A delegation asks twice.
    * `:principal` — who is asked about, `%{type: :user | :team, id: id}`. It
      is a team only when a task is delegated to one.
    * `:task` — the task, read after the engine's locks.
    * `:candidates` — the task's candidate rows that name the principal or one
      of their teams, each `%{type: type, id: id, basis: basis, source: source}`.
      Empty when the host has since removed the holder's rows.

  `ctx` carries `:tenant`, `:instance` (nil for a standalone approval),
  `:candidate_specs` (the step's clauses, from the definition the instance
  pinned; nil for a standalone approval, whose clauses are not kept) and
  `:routing` (the scalars on the task's token).

  **The answer.** Only `:ok` lets the act through. `{:error, reason}`, any other
  term and a raise are refusals: the act returns an `ArgumentError` naming the
  person, the task and the reason (a string reason is used as it is, so write
  one a person can read), and nothing is written. A resolver without the
  callback is not asked, and every act is decided by the rows alone.

  **The basis.** A principal from `candidates/2`, `no_eligible_candidate/2` or
  `escalate/2` may carry `:basis`, a map saying what made them a candidate:

      %{type: :user, id: id, basis: %{"kind" => "role", "role_id" => role_id}}

  The engine stores it on the row and hands it back as a list of maps with
  string keys, one for each answer that named the principal. It does not read
  it. Any one of them still holding is normally enough. Give one to every
  principal, a person named as a person included
  (`%{"kind" => "user"}`, for which the answer is `:ok`): in a merged row, an
  answer without a basis leaves no trace beside one that has it. Keep ids in
  it, not personal data.

  **Rows with no basis.** `basis` is nil on a row written before the host gave
  one, and nothing fills it in. `:source` says what wrote the row, for those
  too: `:clause` (the step's clauses), `:fallback` (`no_eligible_candidate/2`)
  or `:escalation`. Decide from `:source` with `ctx.candidate_specs` and
  `ctx.routing`, for example by resolving the clauses again; for a standalone
  approval, from the task itself (its `node_id` is the approval's key). Or
  answer `:ok`, to let the tasks that were already running finish as they
  began. An escalation
  that names somebody who is a candidate already leaves their row, and its
  basis, as it was.

  **No gap before the write.** The engine asks inside the act's transaction,
  after its own locks (`AshBpmn.LockOrder`), and writes in the same one. What
  the host reads is its own to hold still: read the rows the answer rests on
  with a share lock (`FOR SHARE`), so that a change to them either commits
  first and is seen, or waits until the act has committed. An action that ends
  such a row must not touch a task while it holds that row, or the two can
  deadlock.

  **A task nobody can decide any more** stays as it is: open, or claimed by
  somebody who is refused. The engine does not reassign, cancel or expire it
  for that, and its timers keep running, so an escalation still adds people and
  an expiry still ends it. Otherwise the ways out are
  `AshBpmn.release_task/2`, which takes a claimed task from its holder without
  asking them, a new candidate row written by the host,
  `AshBpmn.withdraw_task/2` for a standalone task and
  `AshBpmn.cancel_instance/2` for a process.
  """

  @typedoc "A candidate clause, as the resolver receives it."
  @type candidate_spec :: %{required(String.t()) => String.t()}

  @typedoc "An exclusion clause, as the resolver receives it."
  @type exclusion_spec :: %{required(String.t()) => String.t()}

  @typedoc """
  A resolved principal. `:basis` is what made them a candidate, in the host's own words; see
  "Asking again at each act" in the moduledoc.
  """
  @type principal :: %{
          required(:type) => :user | :team,
          required(:id) => Ash.UUID.t(),
          optional(:basis) => map() | nil
        }

  @typedoc "Who `still_candidate/2` is asked about, and for which act."
  @type candidacy :: %{
          act: :claim | :complete | :delegate | :receive,
          principal: %{type: :user | :team, id: Ash.UUID.t()},
          task: map(),
          candidates: [
            %{
              type: :user | :team,
              id: Ash.UUID.t(),
              basis: [map()] | nil,
              source: :clause | :fallback | :escalation
            }
          ]
        }

  @doc "Resolves candidate principals from assignment specs."
  @callback candidates(specs :: [candidate_spec()], ctx :: map()) ::
              {:ok, [principal()]} | {:error, term()}

  @doc "Resolves excluded principal ids from exclusion specs."
  @callback exclusions(specs :: [exclusion_spec()], ctx :: map()) ::
              {:ok, [Ash.UUID.t()]} | {:error, term()}

  @doc "Whom an escalation adds to a task. See \"Escalation\" in the moduledoc."
  @callback escalate(task :: map(), ctx :: map()) :: {:ok, [principal()]} | {:error, term()}

  @doc """
  The team ids a person acts for, matched against `:team` candidate rows.

  `ctx` carries `:tenant`. Never called per row. A claim, completion or
  delegation calls it once. The `HumanTask` candidacy read (`:awaiting_actor`)
  calls it each time Ash builds the read's filter, which is more than once in
  a single read, count or counted page (three times for a read under Ash 3.34),
  and once more for every lane a board counts. Keep it cheap: if it queries
  memberships, work them out once per request and put them on the actor, then
  return them from here.
  """
  @callback team_ids(principal :: map(), ctx :: map()) :: [Ash.UUID.t()]

  @doc """
  Who may act on a task whose candidates, minus its exclusions, left nobody.

  Called once, at task creation, and only when that set is empty. See "A task
  nobody can act on" in the moduledoc for `info` and what the engine does with
  the answer.
  """
  @callback no_eligible_candidate(info :: map(), ctx :: map()) ::
              {:ok, [principal()]} | {:error, term()}

  @doc """
  Whether a person still qualifies for a task, asked at each act on it.

  Called in the act's transaction, after the engine's locks. Anything but `:ok`
  refuses the act. See "Asking again at each act" in the moduledoc.
  """
  @callback still_candidate(candidacy :: candidacy(), ctx :: map()) :: :ok | {:error, term()}

  @optional_callbacks escalate: 2, team_ids: 2, no_eligible_candidate: 2, still_candidate: 2

  @doc false
  # The candidate rows `principals` are written as, one for each principal: the same one named
  # by several answers keeps the basis of each.
  @spec candidate_rows([principal()]) :: [map()]
  def candidate_rows(principals) do
    grouped = Enum.group_by(principals, &{&1.type, &1.id}, &Map.get(&1, :basis))

    principals
    |> Enum.uniq_by(&{&1.type, &1.id})
    |> Enum.map(fn %{type: type, id: id} ->
      basis = grouped[{type, id}] |> Enum.flat_map(&List.wrap/1) |> Enum.uniq()
      %{principal_type: type, principal_id: id, basis: if(basis == [], do: nil, else: basis)}
    end)
  end

  @doc """
  The candidates a task is written with, and the `:no_eligible_candidate` event
  data when it had none.

  `eligible` is the candidates minus the exclusions. When it is non-empty, or
  the resolver does not implement `no_eligible_candidate/2`, it is returned
  unchanged with `nil`. Otherwise the resolver's fallback, minus the exclusions,
  is returned with the event data. Both task-creating paths (a diagram's user
  task and `AshBpmn.Changes.RequireApproval`) call this, so they answer an empty
  set the same way.
  """
  @spec settle(module(), [principal()], map(), map()) :: {[principal()], map() | nil}
  def settle(resolver, eligible, info, ctx)

  def settle(_resolver, [_ | _] = eligible, _info, _ctx), do: {eligible, nil}

  def settle(resolver, [], info, ctx) do
    if Code.ensure_loaded?(resolver) and function_exported?(resolver, :no_eligible_candidate, 2) do
      exclusions = info |> Map.get(:exclusions, []) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      {fallback, error} = fallback(resolver, info, ctx)

      # The engine's guarantee, not the host's: an excluded person never comes back in
      # through the fallback, whatever the fallback returned.
      remaining =
        Enum.reject(fallback, fn principal -> principal.id in exclusions end)

      data =
        %{
          "candidates" => length(Map.get(info, :candidates, [])),
          "excluded" => exclusions,
          "fallback" => remaining |> Enum.uniq_by(&{&1.type, &1.id}) |> length(),
          "escalated" => remaining != []
        }
        |> then(&if(error, do: Map.put(&1, "error", error), else: &1))

      {remaining, data}
    else
      {[], nil}
    end
  end

  defp fallback(resolver, info, ctx) do
    case resolver.no_eligible_candidate(info, ctx) do
      {:ok, principals} when is_list(principals) ->
        {principals, nil}

      {:error, reason} ->
        {[], inspect(reason, limit: 5)}

      other ->
        {[], "no_eligible_candidate/2 returned an undeclared shape: #{inspect(other, limit: 5)}"}
    end
  rescue
    exception -> {[], Exception.message(exception)}
  end

  @doc """
  Normalizes a candidate spec into the string-keyed map resolvers receive.

  Accepts what a host may write in a `RequireApproval` change:

      iex> AshBpmn.AssignmentResolver.normalize_candidate_spec({:manager_of, "subject.created_by_id"})
      %{"kind" => "manager_of", "of" => "subject.created_by_id"}

  and passes an already-normalized spec (what the compiler emits) through
  unchanged.
  """
  @spec normalize_candidate_spec(term()) :: candidate_spec()
  def normalize_candidate_spec(%{"kind" => _} = spec), do: stringify(spec)

  def normalize_candidate_spec(%{kind: kind} = spec) do
    %{"kind" => to_string(kind), "of" => value(Map.get(spec, :of))}
  end

  def normalize_candidate_spec({kind, of}) do
    %{"kind" => to_string(kind), "of" => value(of)}
  end

  def normalize_candidate_spec(kind) when is_atom(kind) or is_binary(kind) do
    %{"kind" => to_string(kind), "of" => ""}
  end

  @doc """
  Normalizes an exclusion spec into the string-keyed map resolvers receive.

      iex> AshBpmn.AssignmentResolver.normalize_exclusion_spec("subject.created_by_id")
      %{"who" => "subject.created_by_id"}
  """
  @spec normalize_exclusion_spec(term()) :: exclusion_spec()
  def normalize_exclusion_spec(%{"who" => _} = spec), do: stringify(spec)
  def normalize_exclusion_spec(%{who: who}), do: %{"who" => value(who)}

  def normalize_exclusion_spec(who) when is_atom(who) or is_binary(who) do
    %{"who" => value(who)}
  end

  # Verbatim, aside from stringifying an atom written for convenience.
  defp value(nil), do: ""
  defp value(v), do: to_string(v)

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
