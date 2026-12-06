# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.TestRepo.Migrations.AddExecutionContext do
  @moduledoc """
  The execution context an instance runs in, and the one a signal carries to what it starts.

  Text, nullable, no default: the allowed values live in Ash's `one_of` constraint, and an
  existing row gets NULL, which reads as "no context recorded" and is never taken for live.
  A host gets both columns from `mix ash.codegen`, and decides for itself whether its
  in-flight instances were started as live work.
  """

  use Ecto.Migration

  @tables [:bpmn_instances, :tenant_bpmn_instances, :bpmn_signals, :tenant_bpmn_signals]

  def up do
    for table <- @tables do
      alter table(table) do
        add :execution_context, :text
      end
    end
  end

  def down do
    for table <- @tables do
      alter table(table), do: remove(:execution_context)
    end
  end
end
