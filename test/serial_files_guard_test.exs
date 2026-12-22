# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SerialFilesGuardTest do
  @moduledoc """
  Stops new serial tests and node-global writes in async tests. A test file that is not
  `async: true` runs alone. The files serial today are the seed list below; it only shrinks. A new
  serial file must say, in a comment within 4 lines above `async: false`, which global resource
  forces it. The checks are `ScopedEnv.Guard`'s. Plain file reads, no database.
  """

  use ExUnit.Case, async: true

  @this_file "test/serial_files_guard_test.exs"

  # Serial test files today. Make one async, then delete its line.
  @serial_seed ~w(
    test/ash_bpmn/approvals_test.exs
    test/ash_bpmn/ash_call_test.exs
    test/ash_bpmn/ash_load_test.exs
    test/ash_bpmn/atomic_step_test.exs
    test/ash_bpmn/boundary_timer_test.exs
    test/ash_bpmn/branch_completion_test.exs
    test/ash_bpmn/business_rule_task_test.exs
    test/ash_bpmn/call_activity_start_failure_test.exs
    test/ash_bpmn/call_activity_test.exs
    test/ash_bpmn/cancel_cascade_test.exs
    test/ash_bpmn/changes/start_process_test.exs
    test/ash_bpmn/claim_race_test.exs
    test/ash_bpmn/claim_refused_test.exs
    test/ash_bpmn/conditional_catch_test.exs
    test/ash_bpmn/definition_discard_test.exs
    test/ash_bpmn/definition_resolution_test.exs
    test/ash_bpmn/designer_catalogue_test.exs
    test/ash_bpmn/designer_draft_test.exs
    test/ash_bpmn/engine_test.exs
    test/ash_bpmn/error_boundary_test.exs
    test/ash_bpmn/error_end_test.exs
    test/ash_bpmn/escalation_test.exs
    test/ash_bpmn/execution_context_test.exs
    test/ash_bpmn/expired_no_flow_test.exs
    test/ash_bpmn/expired_outcome_gateway_test.exs
    test/ash_bpmn/expiry_routing_error_test.exs
    test/ash_bpmn/flight_view_test.exs
    test/ash_bpmn/instance_restart_test.exs
    test/ash_bpmn/invocation_key_test.exs
    test/ash_bpmn/join_routing_race_test.exs
    test/ash_bpmn/join_routing_test.exs
    test/ash_bpmn/lock_order_test.exs
    test/ash_bpmn/message_catch_test.exs
    test/ash_bpmn/multi_instance_join_test.exs
    test/ash_bpmn/multi_instance_race_test.exs
    test/ash_bpmn/multi_instance_test.exs
    test/ash_bpmn/no_eligible_candidate_test.exs
    test/ash_bpmn/notices_test.exs
    test/ash_bpmn/oban_wrapper_test.exs
    test/ash_bpmn/parallel_join_test.exs
    test/ash_bpmn/phase3_exit_test.exs
    test/ash_bpmn/policies_test.exs
    test/ash_bpmn/promotion_test.exs
    test/ash_bpmn/recipes_delivery_test.exs
    test/ash_bpmn/recurrence_execution_context_test.exs
    test/ash_bpmn/recurrence_test.exs
    test/ash_bpmn/redrive_test.exs
    test/ash_bpmn/resources_test.exs
    test/ash_bpmn/retry_after_task_test.exs
    test/ash_bpmn/routing_assignment_test.exs
    test/ash_bpmn/runtime_test.exs
    test/ash_bpmn/schedule_test.exs
    test/ash_bpmn/service_task_failure_test.exs
    test/ash_bpmn/signal_flow_test.exs
    test/ash_bpmn/signal_test.exs
    test/ash_bpmn/state_export_test.exs
    test/ash_bpmn/stop_during_claim_test.exs
    test/ash_bpmn/subject_fields_test.exs
    test/ash_bpmn/subject_unreadable_test.exs
    test/ash_bpmn/sweep_executing_test.exs
    test/ash_bpmn/sweep_lost_job_test.exs
    test/ash_bpmn/sweep_race_test.exs
    test/ash_bpmn/sweep_waiting_test.exs
    test/ash_bpmn/tenancy_test.exs
    test/ash_bpmn/terminate_test.exs
    test/ash_bpmn/test_jobs_test.exs
    test/ash_bpmn/timer_catch_test.exs
    test/ash_bpmn/timer_cycle_test.exs
    test/ash_bpmn/timer_job_test.exs
    test/ash_bpmn/timer_ledger_wiring_test.exs
    test/ash_bpmn/timer_moment_test.exs
    test/ash_bpmn/timer_race_test.exs
    test/ash_bpmn/timer_truth_test.exs
    test/ash_bpmn/token_waiting_test.exs
    test/ash_bpmn/trigger_telemetry_test.exs
    test/ash_bpmn/triggered_start_commit_test.exs
    test/ash_bpmn/triggers_runtime_test.exs
    test/ash_bpmn/triggers_test.exs
    test/ash_bpmn/typed_nodes_test.exs
    test/ash_bpmn/wait_boundary_test.exs
    test/ash_bpmn/web_test.exs
    test/ash_bpmn/who_acts_test.exs
  )

  # Async files that write node-global state today (Application.put_env and friends).
  # The list only shrinks: move the write to ScopedEnv.Test, then delete the line.
  @global_write_allow ~w(
    test/ash_bpmn/event_source_test.exs
  )

  defp async?(path), do: path |> File.read!() |> ScopedEnv.Guard.async?()

  defp test_files do
    for path <- Path.wildcard("test/**/*_test.exs"), path != @this_file, do: path
  end

  defp serial_files, do: Enum.reject(test_files(), &async?/1)

  test "a serial test file is on the seed list or names the global resource that forces it" do
    undocumented =
      serial_files()
      |> ScopedEnv.Guard.undocumented_serial()
      |> Enum.map(&(&1 |> String.split(":", parts: 2) |> hd()))

    offences =
      for path <- serial_files(),
          path not in @serial_seed,
          not (File.read!(path) =~ "async: false" and path not in undocumented) do
        "#{path}: not `async: true`. Make it async, or write `async: false` with a comment " <>
          "within 4 lines above it naming the global resource"
      end

    assert offences == []
  end

  test "every serial seed entry is still a serial test file, so the list only shrinks" do
    offences =
      for path <- @serial_seed,
          reason = stale(path),
          do: "#{path}: #{reason}; delete it from the seed list"

    assert offences == []
  end

  test "an async test file writes no node-global state" do
    assert ScopedEnv.Guard.global_writes(test_files(), allow: @global_write_allow) == []
  end

  test "every global-write allowance still writes node-global state, so the list only shrinks" do
    offences =
      for path <- @global_write_allow,
          not File.exists?(path) or ScopedEnv.Guard.global_writes([path]) == [],
          do:
            "#{path}: no longer an async file with a global write; delete it from the allow list"

    assert offences == []
  end

  defp stale(path) do
    cond do
      not File.exists?(path) -> "gone"
      async?(path) -> "now async"
      true -> nil
    end
  end
end
