# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Resources.ProcessEvent do
  @moduledoc """
  Resource macro for BPMN process events (audit log).

  Records process facts that `ash_events` cannot express.  Events are
  append-only (create + read, no update or destroy).

  ## Required options

    * `:domain` — the Ash domain.
    * `:repo` — the `AshPostgres.Repo`.
    * `:instance` — the Instance resource module.

  ## Optional options

    * `:table` — (default `"bpmn_process_events"`).
    * `:tenant?` — (default `false`).
    * `:base` — the module to `use` in place of `Ash.Resource`, so the generated
      resource inherits a host application's base resource (ownership, audit,
      soft delete, tenancy, the policy set). See `AshBpmn.Resources.Base`.
    * `:base_opts` — options passed to `:base` verbatim, with `:domain` filled
      in. Ignored unless `:base` is set.
    * `:policies?` — emit the engine bypass policy (default `true`). Setting it
      to `false` hands the host the entire policy set, including whatever the
      engine needs to function. See `AshBpmn.Checks.AshBpmnInteraction`.
  """

  defmacro __using__(opts) do
    repo = Keyword.fetch!(opts, :repo)
    instance = Keyword.fetch!(opts, :instance)
    table = Keyword.get(opts, :table, "bpmn_process_events")
    tenant? = AshBpmn.Resources.Base.own_tenancy?(opts)
    policies? = Keyword.get(opts, :policies?, true)

    base_use = AshBpmn.Resources.Base.use_call(opts)

    quote do
      unquote(base_use)

      @ash_bpmn_kind :process_event

      def ash_bpmn_kind, do: @ash_bpmn_kind

      postgres do
        table unquote(table)
        repo unquote(repo)
      end

      if unquote(tenant?) do
        multitenancy do
          strategy :attribute
          attribute :organization_id
          global? true
        end
      end

      # The engine's own writes. Without this the resource has an authorizer and
      # -- unless the host adds policies -- no way to satisfy it, which is why
      # every internal call used to pass `authorize?: false`. See
      # `AshBpmn.Checks.AshBpmnInteraction` for what this replaces and what it
      # deliberately does not claim to be.
      if unquote(policies?) do
        policies do
          bypass {AshBpmn.Checks.AshBpmnInteraction,
                  actions:
                    unquote(AshBpmn.Checks.AshBpmnInteraction.engine_actions(:process_event))} do
            authorize_if always()
          end
        end
      end

      attributes do
        uuid_primary_key :id

        # Nullable: standalone approvals (RequireApproval) have no instance.
        attribute :instance_id, :uuid do
          public? true
        end

        attribute :token_id, :uuid do
          public? true
        end

        attribute :node_id, :string do
          public? true
        end

        # Standalone approvals have no instance or node, so the task is the only
        # thing their events can be correlated by.
        attribute :task_id, :uuid do
          public? true
        end

        attribute :kind, :atom do
          allow_nil? false

          constraints one_of: [
                        :instance_started,
                        :node_entered,
                        :node_completed,
                        :gateway_branch_taken,
                        :task_created,
                        # A task's candidates, minus its exclusions, left nobody, and the
                        # host's `no_eligible_candidate/2` was asked who gets it. Names the
                        # task, and whether anyone did.
                        :no_eligible_candidate,
                        :task_claimed,
                        :task_delegated,
                        # A claimed task was given back and is open again. Names who held it,
                        # who released it and why.
                        :task_released,
                        :task_completed,
                        :task_cancelled,
                        :task_expired,
                        # A message catch event was woken by an arriving event. Names the
                        # event that did it, so "why did this resume at 04:12?" is answerable.
                        :message_received,
                        # A signal catch was woken by a throw. Names the signal and the row it
                        # came from, so "why did this resume?" is answerable.
                        :signal_received,
                        # A conditional catch's condition became true and woke its token.
                        :condition_met,
                        # A throw found no signal resource installed. Recorded rather than
                        # raised: the diagram and the host disagree about what is installed,
                        # which retrying cannot fix.
                        :signal_not_delivered,
                        :timer_fired,
                        :timer_cancelled,
                        # A moment (a timer's, or a task's `ash:schedule` due or follow-up date)
                        # could not be resolved from the data: the expression answered null or
                        # something that is not an instant. The instance fails at the node beside
                        # this event, and nothing retries it. Names the moment, the expression
                        # and the reason. See DESIGN.md §11.3.
                        :timer_unresolved,
                        # A timer was not armed, or a repetition not fired, because its moment
                        # had passed and it says `ifPast="skip"` (or a cycle's repetitions were
                        # missed). Carries how many, so "why was nobody reminded?" has an answer.
                        :timer_skipped,
                        # `AshBpmn.reschedule_timers/2` moved an instance's data-driven timers
                        # after the data they read changed: one event per instance, listing
                        # each timer's key and its old and new instants.
                        :timers_rescheduled,
                        # An escalation timer fired and its handler failed. Deliberately not
                        # `:action_failed`, which is what a failed service task passes to
                        # `mark_instance_failed/5` -- anything grepping the log for failed
                        # instances would otherwise start counting escalations that merely
                        # failed to notify while the process ran on perfectly well.
                        :escalation_failed,
                        # An escalation the resolver answered (DESIGN.md §11.6): the principals
                        # it added as candidates, and those refused because the task excludes
                        # them. Carries the timer's key.
                        :task_escalated,
                        # An escalation whose answer, minus the task's exclusions, was nobody
                        # (or a host with no `escalate/2`). Shaped like `:no_eligible_candidate`,
                        # so a host can raise a finding from it; not retried.
                        :escalation_reached_nobody,
                        # A notice handed to the host's `AshBpmn.TaskNotifier` (§11.7).
                        :notice_delivered,
                        # The notifier failed on the timer job's final attempt.
                        :notice_failed,
                        # A timer fired with no notifier configured: nobody was told. Possible
                        # only for a definition published before the publish-time check.
                        :notice_undelivered,
                        :action_invoked,
                        # A service or send task outside `:live` answered from the `ash:stub`
                        # its process declares: nothing was invoked. Carries the context and
                        # the outputs, so "what would this have done?" is a query.
                        :action_simulated,
                        # A service or send task was not run: its instance is not `:live` and
                        # declares no stub, or its context is missing, unknown or unreadable.
                        # Written beside the `:action_failed` that fails the instance; carries
                        # `AshBpmn.EffectRefused`'s reason.
                        :effect_refused,
                        :action_failed,
                        :instance_completed,
                        # One branch of a parallel process reached an end event while others
                        # were still live. Not `:instance_completed`: the process is not
                        # finished, and conflating the two makes a stuck parallel instance
                        # look like a completed one in the log.
                        :branch_completed,
                        # A call activity started its child, and the child finished and woke
                        # the token that was waiting. Two rows, because "it never came back"
                        # and "it was never started" are different findings.
                        :child_started,
                        :child_completed,
                        :instance_failed,
                        # The process reached an error end event: it ended badly by design,
                        # which is not the same finding as `:instance_failed` and must not be
                        # counted with it.
                        :instance_errored,
                        :instance_cancelled,
                        # A restart, from both ends. `:instance_superseded` is written on the
                        # instance that stopped and names its successor; `:instance_restarted`
                        # is written on the instance that started and names its predecessor
                        # and everything the restart threw away. Two rows for the same reason
                        # `:child_started` and `:child_completed` are two: "this one stopped
                        # here" and "that one began there" are different findings, and an
                        # operator reading either instance's log must not have to read the
                        # other one to learn that a restart happened at all.
                        :instance_superseded,
                        :instance_restarted,
                        :sweep_recovered,
                        # A gateway condition that produced FEEL's `null` rather than a
                        # boolean -- a path the subject does not have, a type mismatch. The
                        # branch is not taken, exactly as for `false`, but the two are recorded
                        # differently because a condition that is silently never true looks
                        # identical to one that is legitimately false and is a far worse bug.
                        # Also a conditional catch whose subject could not be read when the
                        # record changed (`"reason" => "subject_unreadable"`).
                        :condition_null,
                        # A terminate end event ended the process. Distinct from
                        # `:instance_completed`, which says the process reached an end; this
                        # says it reached an end *while other branches were still live* and
                        # they were killed. An auditor asking why a parallel branch has no
                        # completion event needs this row to exist.
                        :instance_terminated,
                        # An interrupting boundary event cut an activity's branch off. It is
                        # the answer to the question an auditor actually asks about such a
                        # branch: why does it have a cancelled task and no completion?
                        :activity_interrupted,
                        # A business rule task invoked a decision. Carries the decision
                        # reference, its version and which rules fired -- never the decision's
                        # full output, which belongs to the decision layer's own record.
                        :decision_evaluated
                      ]

          public? true
        end

        attribute :data, :map do
          default %{}
          public? true
        end

        attribute :recorded_at, :utc_datetime_usec do
          allow_nil? false
          default &DateTime.utc_now/0
          public? true
        end

        if unquote(tenant?) do
          attribute :organization_id, :uuid do
            allow_nil? false
            public? true
            writable? false
          end
        end

        timestamps()
      end

      relationships do
        belongs_to :instance, unquote(instance) do
          # Nullable: standalone approvals have no instance to correlate.
          allow_nil? true
          public? true
          destination_attribute :id
        end
      end

      actions do
        read :read do
          primary? true
        end

        create :create do
          accept [:instance_id, :token_id, :node_id, :task_id, :kind, :data]
        end
      end

      code_interface do
        define :create, action: :create
      end
    end
  end
end
