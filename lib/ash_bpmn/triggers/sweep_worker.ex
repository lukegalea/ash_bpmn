# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Triggers.SweepWorker do
  @moduledoc """
  Walks one tenant's event chain and starts the processes its subscriptions ask
  for (TRD §5).

  **This is the driver.** `AshBpmn.Triggers.Nudge` only nudges it, and a lost
  nudge costs latency rather than a missed process: the cron sweep
  (`AshBpmn.Triggers.CronSweep`) walks the cursor and reaches the same events
  regardless.

  ## The arbiter, and why the lock is not it

  The event log cannot be marked — it is an append-only audit chain — so there
  is no per-row state to reconcile against, and two writers advancing an
  unmarkable stream need an arbiter. The TRD diagram puts a per-tenant
  `pg_advisory_xact_lock` at the top of the sweep; the reference application
  learned, by running it, that **one transaction around the whole batch cannot
  be the lock's scope**: a Postgres error anywhere in a transaction aborts it,
  so one bad event would take the batch — other events' instances and the
  cursor advance included — leaving no record of having tried.

  So both lessons are kept. The **scope** is per event: each event's funnel runs
  in its own transaction, so one bad event costs one event's work, never the
  batch. The **lock** remains, taken inside each of those transactions and
  inside the cursor advance, keyed `(class, tenant)` — the two-integer form,
  class derived from a fixed name (`:erlang.crc32`, stable across nodes) and
  the tenant hashed the same way, mirroring `ash_events`' two-element key
  discipline so the sweep serializes against concurrent sweeps of the same
  tenant at event granularity.

  The arbiter proper is `Dispatch`'s `[:subscription_id, :event_id]` identity,
  written **in the same transaction as the instance start** — so a racing
  sweep's duplicate insert conflicts and its instance rolls back with it. Two
  concurrent sweeps therefore cost duplicated work, not duplicated processes,
  and the cursor makes completeness independent of either: an event a racing
  sweep missed is still behind some cursor and gets picked up.

  ## The cursor advances past failures, once they are rows

  A subscription whose guard records `:guard_error`, whose decision errors, or
  whose process key has no published definition records a failed dispatch
  **and the cursor still moves**. A broken subscription must never wedge a
  tenant's event stream. The failure is a queryable row rather than a stuck
  queue, which is the difference between a problem someone finds and a problem
  someone reports.

  The same holds when the funnel itself raises. The event's transaction rolls
  back, taking any row it wrote with it, so the sweep writes the `:failed` rows
  (`AshBpmn.Triggers.Correlator.record_aborted/4`, reason `:funnel_error`, the
  message in `error`) in a **fresh** transaction under the same lock. If even
  that cannot be written, the job raises and the cursor stays where it was:
  an event is passed only once it has left a row, so a failure can be found and
  re-driven instead of vanishing behind the cursor.

  ## A fresh cursor starts at the newest event

  Starting a new cursor at zero would walk the tenant's entire history and
  start a process for every historical event that matches — the first symptom
  is the queue rather than the mistake. A subscription fires on what happens
  *after* it exists, so a cursor created by the sweep begins at the log's
  current high-water mark (`AshBpmn.EventSource.high_water/2`): the adapter's
  `latest_sequence/1` when it implements it, otherwise found by paging
  `stream/3` once — a one-time cost per tenant, paid before anything
  dispatches. (The publish lane may create the cursor earlier; the sweep only
  creates it when absent.)

  Reading `sequence > cursor` is safe because, within a tenant, sequence order
  is commit order — a guarantee the configured adapter *declares* per chain via
  `order_guarantee/1`; a `:best_effort` chain (the NULL-tenant chain, for an
  `ash_events`-backed adapter) is dispatched with no ordering promise.

  ## Batch and telemetry

  A batch is 500 events, bounded so a large backlog is swept in several passes
  rather than one very long job; the next sweep continues from the cursor. Each
  batch emits `[:ash_bpmn, :triggers, :sweep]` telemetry — measurements
  `:duration_ms`, `:events` and, when the adapter implements
  `latest_sequence/1`, `:lag`; metadata `:tenant` and `:last_sequence` — which
  is what makes the one-sweeper-per-tenant throughput ceiling (TRD §12)
  visible rather than anecdotal. See `AshBpmn.Triggers.Telemetry`.
  """

  use Oban.Worker, max_attempts: 3

  require Ash.Query
  require Logger

  alias AshBpmn.Config
  alias AshBpmn.LockOrder
  alias AshBpmn.Runtime.Oban, as: BpmnOban
  alias AshBpmn.Runtime.Step
  alias AshBpmn.Scope
  alias AshBpmn.Triggers.Correlator
  alias AshBpmn.Triggers.Resources

  # Bounded so a tenant with a large backlog is swept in several passes rather
  # than one very long job. The next sweep continues from the cursor.
  @batch 500

  # The lock's class half: a fixed name hashed deterministically (crc32 is
  # node-stable, unlike phash2), so every node derives the same key space. The
  # two-integer form mirrors ash_events' per-tenant key discipline; Postgres
  # treats a one-argument lock as a *different* lock space, so mixing forms
  # would silently un-serialize. Folded into the signed-32 range the two-form
  # `pg_advisory_xact_lock/2` requires.
  @sweep_lock_crc :erlang.crc32("ash_bpmn_triggers_sweep")

  @lock_class if @sweep_lock_crc >= 0x80000000,
                do: @sweep_lock_crc - 0x1_0000_0000,
                else: @sweep_lock_crc

  def queue, do: Config.queue()

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    started = System.monotonic_time(:millisecond)
    tenant = args["tenant"]

    ctx = context(args["domain"], tenant)
    %{scope: scope, resources: resources, event_source: event_source} = ctx
    repo = AshPostgres.DataLayer.Info.repo(resources.cursor)

    # Through the cursor store rather than the cursor resource, per ADR 0036. The sweep does
    # not care where the position is kept, which is what lets it be moved.
    store_ctx = %{resources: resources, scope: scope, event_source: event_source}
    {:ok, position} = AshBpmn.Triggers.CursorStore.impl().read(tenant, store_ctx)

    case event_source.stream(tenant, position, @batch) do
      {:ok, {[], _}} ->
        telemetry(started, tenant, position, 0, event_source)
        :ok

      {:ok, {events, _}} ->
        subscriptions = subscriptions(resources.subscription, scope, position)

        Enum.each(events, &dispatch_isolated(repo, tenant, &1, subscriptions, ctx))

        last_sequence = event_source.sequence(List.last(events))

        # Still inside the per-tenant advisory lock the dispatch loop holds: the position must
        # not move for a batch another sweep is also walking.
        advance_position(repo, tenant, last_sequence, store_ctx)
        telemetry(started, tenant, last_sequence, length(events), event_source)

        :ok
    end
  end

  @doc """
  The context the sweep runs the funnel in for `tenant`: the scope it acts with, the trigger
  resources of `domain` (a module, its name, or `nil` to scan the configured domains) and
  the configured `AshBpmn.EventSource`. For running the funnel outside a sweep, as a
  re-drive does (`AshBpmn.Triggers.Correlator.dispatch_event/4`).

  Raises, with an instructive message, when no event source is configured: the sweep is the
  one caller that cannot work without the host's log.
  """
  @spec context(module() | String.t() | nil, term()) :: map()
  def context(domain, tenant) do
    event_source = Config.event_source!()
    {domain, resources} = Resources.resolve!(domain)

    %{
      scope: %Scope{Scope.from_job(%{"tenant" => tenant}, :sweep) | domain: domain},
      tenant: tenant,
      domain: domain,
      resources: resources,
      event_source: event_source
    }
  end

  @doc """
  Takes `tenant`'s sweep lock for the rest of the current transaction on `repo`, after the
  host's own lock if it has one (`AshBpmn.LockOrder`).

  Every write the sweep makes for a tenant holds it, so anything else that runs the funnel
  for that tenant (a re-drive) and takes it too is serialized against the sweep at event
  granularity. Call it inside a transaction: outside one the lock is released at once.
  """
  @spec lock_tenant(module(), term()) :: :ok
  def lock_tenant(repo, tenant) do
    :ok = LockOrder.host_lock!(tenant)
    repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [@lock_class, tenant_key(tenant)])
    :ok
  end

  # Each event is dispatched in **its own transaction**, under the per-tenant
  # advisory lock. See the moduledoc for why the lock's scope is the event and
  # not the batch — found by building the batch-sized alternative and watching
  # one bad event take the whole sweep, instance and all.
  #
  # The transaction is the outermost step (`AshBpmn.Runtime.Step.boundary/1`): an instance it
  # starts takes its first step once the start and its dispatch row have committed, as a job
  # inserted here would under production Oban. The rescue is inside the boundary, so only the
  # funnel's own failure is recorded as one: what the started instance does next is not the
  # funnel's, and nothing it deferred runs when the funnel rolled back.
  defp dispatch_isolated(repo, tenant, event, subscriptions, ctx) do
    outcome =
      Step.boundary(fn ->
        try do
          repo.transaction(fn ->
            lock_tenant(repo, tenant)
            Correlator.dispatch_event(event, subscriptions, ctx)
          end)
        rescue
          e -> {:raised, Exception.message(e)}
        end
      end)

    case outcome do
      {:ok, _} ->
        :ok

      # A statement failed inside the funnel and the transaction could not commit. Nothing it
      # wrote survived, so it is recorded like a raise.
      {:error, reason} ->
        record_aborted(repo, tenant, event, subscriptions, ctx, inspect(reason, limit: 10))

      {:raised, message} ->
        record_aborted(repo, tenant, event, subscriptions, ctx, message)
    end
  end

  # In a transaction of its own: the funnel's rolled back. A failure here raises out of the
  # job, so the cursor does not pass an event that left no row.
  defp record_aborted(repo, tenant, event, subscriptions, ctx, message) do
    Logger.error(
      "ash_bpmn trigger dispatch for event #{event_id(event)} failed and was rolled back: " <>
        message
    )

    {:ok, :ok} =
      repo.transaction(fn ->
        lock_tenant(repo, tenant)
        Correlator.record_aborted(event, subscriptions, ctx, message)
      end)

    :ok
  end

  defp advance_position(repo, tenant, last_sequence, store_ctx) do
    repo.transaction(fn ->
      lock_tenant(repo, tenant)
      AshBpmn.Triggers.CursorStore.impl().advance(tenant, last_sequence, store_ctx)
    end)

    :ok
  end

  defp signed32(n) when n >= 0x80000000, do: n - 0x1_0000_0000
  defp signed32(n), do: n

  # crc32 is deterministic across nodes and architectures; term_to_binary of a
  # UUID string or an integer is stable for a given tenant value, which is all
  # a lock key needs. The NULL-tenant chain gets a key of its own (`0`), never
  # a shared one.
  defp tenant_key(tenant), do: tenant |> :erlang.term_to_binary() |> :erlang.crc32() |> signed32()

  defp event_id(event) do
    if is_map(event) and is_map_key(event, :id), do: event.id, else: inspect(event)
  end

  # One read per batch: the funnel's per-event match is in-memory against this
  # list. Published **and enabled**, message kind only — a disabled
  # subscription is not matched, and nothing is recorded for it (which is also
  # why disabling is not retroactive: the rows and instances that predate the
  # switch are history, not pending work).
  #
  # Plus the superseded versions whose window still reaches past the cursor: the
  # events committed before their successor was published are still theirs (see
  # `AshBpmn.Resources.Subscription`). The funnel offers each event only to the
  # version in force for it.
  defp subscriptions(subscription_resource, scope, position) do
    subscription_resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      enabled == true and kind == :message and
        (status == :published or
           (status == :retired and not is_nil(retired_sequence) and
              retired_sequence > ^position))
    )
    |> Ash.read!(Scope.engine(scope))
  end

  # After the batch has committed: the lag read is the adapter's, and a lag read that raises
  # must not undo or repeat a batch that already advanced the cursor.
  defp telemetry(started, tenant, last_sequence, events, event_source) do
    AshBpmn.Triggers.Telemetry.sweep(
      tenant,
      last_sequence,
      events,
      System.monotonic_time(:millisecond) - started,
      event_source
    )
  end

  @doc """
  Enqueues a sweep for every configured tenant.

  The cron entry's fan-out. Deliberately per tenant rather than one job walking
  everything: the ordering guarantee the cursor relies on holds *within* a
  tenant and nowhere else, so a global sweep would be a global cursor, which
  the design refuses. Tenants come from `config :ash_bpmn, trigger_tenants:` —
  a list or an `{m, f, a}` (the `ash_oban` `list_tenants` pattern), evaluated
  per call, so a host whose tenant list lives in the database plugs its loader
  in here.

  Each insert is `unique` over a five-second window per tenant, so a cron tick
  landing on top of a nudge-driven sweep does not double-enqueue.
  """
  @spec enqueue_all() :: :ok
  def enqueue_all do
    Enum.each(Config.trigger_tenants(), fn tenant ->
      BpmnOban.insert(
        __MODULE__,
        %{"tenant" => tenant},
        unique: [period: 5, keys: [:tenant], states: [:available, :scheduled]]
      )
    end)

    :ok
  end

  @doc """
  The `Oban.Plugins.Cron` entry for the trigger sweep, for a host's crontab:

      {Oban.Plugins.Cron,
       crontab: [
         AshBpmn.Triggers.SweepWorker.cron_entry()
       ]}

  A separate worker fans this out to one `SweepWorker` per tenant every minute
  (`AshBpmn.Triggers.CronSweep`) — the cron entry has to be a single job and
  the sweep has to be per tenant. The queue option is stated here rather than
  left to `AshBpmn.Config.queue/0` because a crontab is evaluated in
  `config/*.exs`, where application env is not yet available to read.
  """
  @spec cron_entry() :: {String.t(), module(), keyword()}
  def cron_entry do
    {"* * * * *", AshBpmn.Triggers.CronSweep, queue: :bpmn, max_attempts: 1}
  end
end
