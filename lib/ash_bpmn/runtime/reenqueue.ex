# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.Reenqueue do
  @moduledoc """
  Gives a token that already stands at a node another advance job.

  Two things do: the recovery sweep, for a step that lost its job, and
  `AshBpmn.retry_instance/2`, for one the engine gave up on. Everything else that inserts an
  advance job made its token in the same step, and knows what to say in it.

  An advance job says more than which token to run. The one after a human task also carries the
  task's outcome, and nothing on the token repeats it: a gateway there reads it as
  `task.outcome`, and a job without it takes the gateway's default flow, so an approval
  becomes a refusal. `outcome/4` finds it again, or says that it cannot.
  """

  require Ash.Query

  alias AshBpmn.{DefinitionLoader, Scope}
  alias AshBpmn.Runtime.AdvanceWorker
  alias AshBpmn.Runtime.Oban, as: BpmnOban

  # How far apart a token and the job it was made with can be. One step inserts both.
  @made_together_seconds 60

  @doc """
  The outcome the token's first job carried: `{:ok, outcome}`, `{:ok, nil}` for a step no
  decision led to, or `:unknown`.

  A token names the one it came from as its parent, so the answer is on the task that token
  stood at. A token made before tokens did is answered by its jobs, if Oban still has them: by
  any that names an outcome, or by the one it was made with. A later job that names none
  proves nothing, since a retry used to leave it out. Failing all of that, with a task decided
  on the way here, the outcome may be lost, and a person decides.
  """
  @spec outcome(map(), struct(), struct(), Scope.t()) :: {:ok, String.t() | nil} | :unknown
  def outcome(resources, token, instance, scope) do
    case tasks_before(resources, token, instance, scope) do
      [] ->
        {:ok, nil}

      decided when is_binary(token.parent_token_id) ->
        {:ok, outcome_of(Enum.find(decided, &(&1.token_id == token.parent_token_id)))}

      _decided ->
        outcome_in(BpmnOban.jobs_of(AdvanceWorker, %{"token_id" => token.id}), token)
    end
  end

  @doc "Inserts the token's new advance job, with `outcome` as `outcome/4` found it."
  @spec insert!(struct(), String.t() | nil, Scope.t()) :: Oban.Job.t()
  def insert!(token, outcome, scope) do
    args = %{
      "instance_id" => token.instance_id,
      "token_id" => token.id,
      "node_id" => token.node_id
    }

    args = if outcome, do: Map.put(args, "task_outcome", outcome), else: args
    {:ok, job} = BpmnOban.insert(AdvanceWorker, Scope.to_job_args(scope, args))
    job
  end

  defp tasks_before(resources, token, instance, scope) do
    graph =
      DefinitionLoader.load!(resources.definition, instance.definition_id, instance, scope).graph

    nodes =
      for {_id, %{"to" => to, "from" => from}} <- graph["flows"] || %{},
          to == token.node_id,
          get_in(graph, ["nodes", from, "type"]) == "userTask",
          do: from

    if nodes == [] do
      []
    else
      resources.human_task
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        instance_id == ^instance.id and node_id in ^nodes and status == :completed
      )
      |> Ash.read!(Scope.engine(scope))
    end
  end

  # An expiry decides the task and sends its token on without an outcome.
  @doc false
  @spec outcome_of(map() | nil) :: String.t() | nil
  def outcome_of(nil), do: nil
  def outcome_of(%{outcome: "expired", decided_by_id: nil}), do: nil
  def outcome_of(%{outcome: outcome}), do: outcome

  # The job past a task names the outcome even when it is nil, so a job without the key is
  # either the first job of a token no task sent, or a later one that left it out.
  defp outcome_in(jobs, token) do
    case Enum.find(jobs, &is_map_key(&1.args, "task_outcome")) do
      %{args: %{"task_outcome" => outcome}} -> {:ok, outcome}
      nil -> if made_with?(List.first(jobs), token), do: {:ok, nil}, else: :unknown
    end
  end

  defp made_with?(nil, _token), do: false

  defp made_with?(job, token),
    do: abs(DateTime.diff(job.inserted_at, utc(token.inserted_at))) <= @made_together_seconds

  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
end
