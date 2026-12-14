# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.TestRepo.Migrations.AddTokenLockVersion do
  @moduledoc """
  For the test host only: its tokens carry an optimistic lock, as those of a host do whose base
  resource puts one on every update. Nothing the package asks a host to add.
  """

  use Ecto.Migration

  def change do
    alter table(:bpmn_tokens) do
      add :lock_version, :integer, null: false, default: 1
    end
  end
end
