# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmnDev.Repo.Migrations.AddCandidateBasis do
  @moduledoc """
  Adds `basis` to the candidate table: what made each principal a candidate. Nil on old rows.
  """

  use Ecto.Migration

  def up do
    alter table(:bpmn_task_candidates) do
      add :basis, {:array, :map}
    end
  end

  def down do
    alter table(:bpmn_task_candidates), do: remove(:basis)
  end
end
