# A Mix CLI task communicates through exit codes: `run/1` ends in `exit/1` on
# every failing arm and returns `:ok` on success, and dialyzer's success typing
# cannot see past the exits. The exit codes are the task's contract
# (0 proved/bounded, 1 violated, 2 usage/compile failure).
[
  {"lib/mix/tasks/ash_bpmn.check.ex", "Function run/1 has no local return."}
]
