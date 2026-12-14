# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.CommittedCase do
  @moduledoc """
  Case template for tests of what several connections do to the same rows: every process has a
  connection of its own, its transactions commit, and the tables are emptied afterwards.
  """

  use ExUnit.CaseTemplate

  alias AshBpmn.Test.Audited
  alias AshBpmn.TestRepo
  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import AshBpmn.CommittedCase
      alias AshBpmn.TestRepo
    end
  end

  setup do
    Sandbox.mode(TestRepo, :auto)

    on_exit(fn ->
      Audited.off()
      Application.delete_env(:ash_bpmn, :host_lock)
      empty!()
      Sandbox.mode(TestRepo, :manual)
    end)
  end

  defp empty! do
    %{rows: rows} =
      TestRepo.query!("""
      SELECT quote_ident(tablename) FROM pg_tables
      WHERE schemaname = 'public' AND tablename <> 'schema_migrations'
      """)

    TestRepo.query!("TRUNCATE #{Enum.map_join(rows, ", ", &hd/1)} CASCADE")
  end

  @doc """
  Runs `funs` so that each is waiting behind what `hold` locks before the next one starts, and
  then lets them go: Postgres gives the lock to them in that order. Returns what each returned,
  with a raise as `{:raised, message}`.
  """
  def in_turn(hold, funs) do
    test = self()

    holder =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          hold.()
          send(test, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000

    tasks =
      for {fun, place} <- Enum.with_index(funs, 1) do
        task = Task.async(fn -> outcome(fun) end)
        await_waiting!(place)
        task
      end

    send(holder.pid, :release)
    {:ok, :ok} = Task.await(holder)
    Task.await_many(tasks, 30_000)
  end

  @doc "Whether Postgres ended one of `results` to resolve a deadlock."
  def deadlock?(results),
    do: inspect(results, limit: :infinity, printable_limit: :infinity) =~ "40P01"

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, Exception.message(error)}
  end

  @doc "Returns once `count` connections wait for a lock."
  # Polled: Postgres does not say when a connection starts to wait.
  def await_waiting!(count, attempts \\ 500) do
    %{rows: [[waiting]]} =
      TestRepo.query!("""
      SELECT count(*) FROM pg_stat_activity
      WHERE datname = current_database() AND wait_event_type = 'Lock'
      """)

    cond do
      waiting >= count ->
        :ok

      attempts == 0 ->
        flunk("#{waiting} of #{count} connections wait for a lock")

      true ->
        Process.sleep(10)
        await_waiting!(count, attempts - 1)
    end
  end
end
