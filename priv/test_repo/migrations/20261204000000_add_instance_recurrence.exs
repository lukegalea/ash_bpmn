# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.TestRepo.Migrations.AddInstanceRecurrence do
  @moduledoc """
  The process key an instance runs, and the recurrence key of a process that declares
  `ash:recurrence`. Existing rows get NULL for both. The index is partial, over running
  instances that carry a recurrence key, which is the lookup a recurring start makes. A host
  gets the same from `mix ash.codegen`.
  """

  use Ecto.Migration

  def up do
    for table <- [:bpmn_instances, :tenant_bpmn_instances] do
      alter table(table) do
        add :process_key, :text
        add :recurrence_key, :text
      end
    end

    create index(:bpmn_instances, [:process_key, :recurrence_key],
             where: "recurrence_key IS NOT NULL AND status = 'running'",
             name: "bpmn_instances_open_recurrence_index"
           )

    create index(:tenant_bpmn_instances, [:organization_id, :process_key, :recurrence_key],
             where: "recurrence_key IS NOT NULL AND status = 'running'",
             name: "tenant_bpmn_instances_open_recurrence_index"
           )
  end

  def down do
    drop index(:bpmn_instances, [:process_key, :recurrence_key],
           name: "bpmn_instances_open_recurrence_index"
         )

    drop index(:tenant_bpmn_instances, [:organization_id, :process_key, :recurrence_key],
           name: "tenant_bpmn_instances_open_recurrence_index"
         )

    for table <- [:bpmn_instances, :tenant_bpmn_instances] do
      alter table(table) do
        remove :process_key
        remove :recurrence_key
      end
    end
  end
end
