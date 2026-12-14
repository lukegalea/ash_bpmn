# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SubjectUnreadable do
  @moduledoc """
  The record a process or a task is about could not be read.

  Raised by `AshBpmn.Subject.load/3`. Not raised for a record that is not there, nor for a
  process about nothing: those are answers, and the subject is then `nil`.

  ## Fields

    * `:subject_type`, `:subject_id` — the record that was asked for.
    * `:reason` — the exception the read raised, or `:no_such_module` when `:subject_type`
      names a module this application does not have.
  """

  @type t :: %__MODULE__{
          subject_type: String.t(),
          subject_id: term(),
          reason: Exception.t() | :no_such_module
        }

  defexception [:subject_type, :subject_id, :reason]

  @impl true
  def message(%__MODULE__{} = e) do
    "the subject #{e.subject_type} #{e.subject_id} could not be read: #{why(e.reason)}"
  end

  defp why(:no_such_module), do: "there is no such module"
  defp why(reason), do: Exception.message(reason)
end
