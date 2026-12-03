# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.EffectRefused do
  @moduledoc """
  An effect was refused because the work is not `:live`, or its context could not be used.

  Raised by nothing; returned. A service or send task that is refused fails its instance at
  the task at once, with an `:action_failed` event whose reason is `"effect_refused"` and an
  `:effect_refused` event carrying the fields below. It is not retried: the same context gives
  the same answer. `AshBpmn.decide/2` returns it as `{:error, %AshBpmn.EffectRefused{}}`.

  ## Fields

    * `:action` — the action string (`ash:taskConfig action=`, or a task's `on_complete`), or
      the `ash:call` ref.
    * `:node_id` — the task's node, `nil` for a standalone approval.
    * `:execution_context` — the context, when it could be read.
    * `:reason` — why:
      * `:not_live` — the context is `:scenario`, `:eval` or `:shadow` and no `ash:stub` is
        declared for the task;
      * `:missing` — no context was recorded;
      * `:unknown` — the recorded value is not one of the four;
      * `:unreadable` — the value could not be read at all.

  See `AshBpmn.ExecutionContext`.
  """

  @type reason :: :not_live | AshBpmn.ExecutionContext.problem()

  @type t :: %__MODULE__{
          action: String.t() | nil,
          node_id: String.t() | nil,
          execution_context: AshBpmn.ExecutionContext.t() | nil,
          reason: reason()
        }

  defexception [:action, :node_id, :execution_context, :reason]

  @impl true
  def message(%__MODULE__{} = e) do
    "#{subject(e)} was not run: #{why(e)}"
  end

  @doc "The refusal as event data: string keys, for a process event."
  @spec to_event_data(t()) :: map()
  def to_event_data(%__MODULE__{} = e) do
    %{
      "action" => e.action,
      "reason" => to_string(e.reason),
      "execution_context" => e.execution_context && to_string(e.execution_context)
    }
  end

  defp subject(%{node_id: nil, action: action}), do: "action '#{action}'"
  defp subject(%{node_id: node_id, action: action}), do: "task '#{node_id}' ('#{action}')"

  defp why(%{reason: :not_live, execution_context: context}),
    do: "the work runs in #{inspect(context)}, and no ash:stub is declared for it"

  defp why(%{reason: :missing}),
    do: "no execution context is recorded, and an effect is never assumed live"

  defp why(%{reason: :unknown}),
    do: "the recorded execution context is not one of :live, :scenario, :eval or :shadow"

  defp why(%{reason: :unreadable}),
    do: "the execution context could not be read"
end
