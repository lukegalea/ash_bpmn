# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.CandidateUnchecked do
  @moduledoc """
  Whether a person still qualifies for a task could not be checked, so the act did not happen.

  Returned by every act that asks `c:AshBpmn.AssignmentResolver.still_candidate/2` when the
  question got no answer: the callback raised, threw, exited, returned an exception as its
  error or returned something it does not declare, or the record the task is about could not be
  read. It says nothing about the person, and the same act may succeed on a later attempt. A
  refusal is an `ArgumentError`.

  The message does not repeat the error, whose text can hold a query or a record's values.
  Read `:reason` for it: a host that retries a deadlock finds the database's error there.

  ## Fields

    * `:principal` — who was asked about, `%{type: type, id: id}`.
    * `:task_id` — the task.
    * `:reason` — the exception, `{:throw, value}` or `{:exit, reason}`, or `{:answer, term}`
      for an answer the callback does not declare.
  """

  @type t :: %__MODULE__{
          principal: %{type: :user | :team, id: term()},
          task_id: term(),
          reason: Exception.t() | {:throw | :exit | :answer, term()}
        }

  defexception [:principal, :task_id, :reason]

  @impl true
  def message(%__MODULE__{principal: principal, task_id: task_id}) do
    "whether #{principal.type} #{principal.id} still qualifies for task #{task_id} " <>
      "could not be checked; try again"
  end
end
