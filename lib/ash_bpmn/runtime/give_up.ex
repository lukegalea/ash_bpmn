# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.GiveUp do
  @moduledoc false

  # What the engine writes when it cannot take a token any further: the token dead, the instance
  # `:failed`, and an `:action_failed` event naming the node and the error. The caller is inside
  # a step, so the three commit together.
  #
  # The token is killed rather than left `:executing` because `:executing` means "a job is
  # running this", and nothing is: the recovery sweep would take it for work that lost its
  # worker and run the node again. `AshBpmn.retry_instance/2` finds it by the `token_id` on the
  # event and brings it back.

  alias AshBpmn.{FlightView, Scope}

  # `why` overrides the default reason, `"max_attempts_exceeded"`, for a give-up that is not
  # about attempts. Its `:also` is a second event, `{kind, data}`, for an incident.
  @doc false
  @spec write!(map(), map(), map(), String.t(), Scope.t(), map()) :: :ok
  def write!(resources, instance, token, error, scope, why \\ %{}) do
    {also, why} = Map.pop(why, :also)
    killed = resources.token.kill!(token, Scope.engine(scope))
    FlightView.token_moved(instance, killed)

    if instance.status == :running do
      resources.instance.mark_failed!(instance, Scope.engine(scope))
    end

    record!(
      resources,
      instance,
      token,
      :action_failed,
      Map.merge(
        %{
          "reason" => "max_attempts_exceeded",
          "attempts" => token.attempts,
          # Bounded: the event is the engine's diagnostic, not a copy of the host's error log.
          "error" => String.slice(error, 0, 500)
        },
        why
      ),
      scope
    )

    with {kind, data} <- also, do: record!(resources, instance, token, kind, data, scope)
    :ok
  end

  defp record!(resources, instance, token, kind, data, scope) do
    resources.process_event.create!(
      %{
        instance_id: instance.id,
        token_id: token.id,
        kind: kind,
        node_id: token.node_id,
        data: data
      },
      Scope.engine(scope)
    )
  end
end
