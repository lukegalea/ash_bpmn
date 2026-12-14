# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.RowVersion do
  @moduledoc """
  An optimistic lock on `lock_version`: an update of a record somebody else has written since it
  was read matches no row, and is refused as stale.

  What Ash's `optimistic_lock/1` does, which a host's base resource may put on every resource it
  makes. Its atomic form needs database functions this test repo does not install.
  """
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> seen()
    |> Ash.Changeset.force_change_attribute(:lock_version, changeset.data.lock_version + 1)
  end

  @impl true
  def atomic(changeset, _opts, _context),
    do: {:atomic, seen(changeset), %{lock_version: expr(lock_version + 1)}}

  defp seen(%{data: %{lock_version: version}} = changeset) when is_integer(version),
    do: Ash.Changeset.filter(changeset, expr(lock_version == ^version))

  defp seen(changeset), do: changeset
end
