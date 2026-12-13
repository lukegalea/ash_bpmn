# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.Audited do
  @moduledoc """
  One lock taken with every write, as a host whose audit log is written in order has it: an
  update or a destroy takes it just before its row is written, and a create once its row is.
  Off unless a test turns it on (`on/0`).

  On the definition, the instance and the human task, and not on the engine's own bookkeeping
  (tokens, events, timers), which is how a host tends to have it.
  """

  use Ash.Resource.Change

  alias AshBpmn.TestRepo

  @key 4_217

  def on, do: :persistent_term.put(__MODULE__, true)
  def off, do: :persistent_term.erase(__MODULE__)

  @doc "Waits for the lock and holds it until the enclosing transaction ends."
  def lock!, do: TestRepo.query!("SELECT pg_advisory_xact_lock($1)", [@key])

  @doc "The same, as the `:host_lock` a host configures: it is given the tenant first."
  def lock!(tenant, test_pid) do
    send(test_pid, {:host_lock, tenant})
    lock!()
  end

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      not :persistent_term.get(__MODULE__, false) ->
        changeset

      changeset.action_type == :create ->
        Ash.Changeset.after_action(changeset, &written/2, prepend?: true)

      true ->
        Ash.Changeset.before_action(changeset, &locked/1)
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp written(_changeset, record) do
    lock!()
    {:ok, record}
  end

  defp locked(changeset) do
    lock!()
    changeset
  end
end
