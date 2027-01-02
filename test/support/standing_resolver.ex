# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.StandingResolver do
  @moduledoc """
  `AshBpmn.Test.Resolver` with a `still_candidate/2`, for the tests of a host that is asked
  again at each act on a task.

  A separate module, so every other test keeps running against a host that does not implement
  the callback. What it answers and whom it names are staged in the process dictionary: the
  engine calls a resolver from the process that acts.
  """

  @behaviour AshBpmn.AssignmentResolver

  alias AshBpmn.Test.Resolver

  @impl true
  def candidates(specs, ctx), do: staged(:candidates) || Resolver.candidates(specs, ctx)

  @impl true
  defdelegate exclusions(specs, ctx), to: Resolver

  @impl true
  defdelegate escalate(task, ctx), to: Resolver

  @impl true
  defdelegate team_ids(principal, ctx), to: Resolver

  @impl true
  def no_eligible_candidate(_info, _ctx), do: staged(:fallback) || {:ok, []}

  @impl true
  def still_candidate(candidacy, ctx) do
    Process.put({__MODULE__, :asked}, asked() ++ [{candidacy, ctx}])

    case staged(:answer) do
      nil -> :ok
      fun when is_function(fun, 2) -> fun.(candidacy, ctx)
      fun -> fun.(candidacy)
    end
  end

  @doc "Stages what `:candidates`, `:fallback` or `:answer` (a function of the candidacy, or of it and the context) gives."
  def stage(what, value), do: Process.put({__MODULE__, what}, value)

  @doc "The `{candidacy, ctx}` pairs the callback was asked with, in order."
  def asked, do: Process.get({__MODULE__, :asked}, [])

  @doc "The acts the callback was asked about, each with the id it was asked about."
  def acts,
    do: Enum.map(asked(), fn {candidacy, _ctx} -> {candidacy.act, candidacy.principal.id} end)

  defp staged(what), do: Process.get({__MODULE__, what})
end

defmodule AshBpmn.Test.RowStandingResolver do
  @moduledoc """
  A resolver whose answer is a row: a person qualifies while the `bpmn_test_subjects` row their
  candidacy's basis names is still called `"in force"`.

  `locking/1` chooses whether the row is read with a share lock, and `tell/1` a process that is
  told when the answer is in and then waited for. Both are application-wide, since the acts in
  a race run in processes of their own.
  """

  alias AshBpmn.Test.Resolver
  alias AshBpmn.TestRepo

  defdelegate candidates(specs, ctx), to: Resolver
  defdelegate exclusions(specs, ctx), to: Resolver
  defdelegate escalate(task, ctx), to: Resolver

  def still_candidate(%{candidates: candidates}, _ctx) do
    opts = Application.get_env(:ash_bpmn, __MODULE__, [])
    lock = if opts[:lock?], do: " FOR SHARE", else: ""

    in_force? =
      for %{basis: basis} <- candidates, %{"row" => id} <- basis || [], reduce: false do
        found? ->
          %{rows: rows} =
            TestRepo.query!("SELECT name FROM bpmn_test_subjects WHERE id = $1" <> lock, [
              Ecto.UUID.dump!(id)
            ])

          found? or rows == [["in force"]]
      end

    if pid = opts[:tell] do
      send(pid, {:answered, self()})

      receive do
        :go_on -> :ok
      end
    end

    if in_force?, do: :ok, else: {:error, "the assignment has ended"}
  end
end
