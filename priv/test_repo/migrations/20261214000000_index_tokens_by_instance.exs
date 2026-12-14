# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.TestRepo.Migrations.IndexTokensByInstance do
  @moduledoc """
  The tokens of an instance, by the instance. The tenant copy does not lead with the tenant: the
  sweep reads across tenants. A host gets the same from `mix ash.codegen`, built concurrently.
  """

  use Ecto.Migration

  def change do
    create index(:bpmn_tokens, [:instance_id], name: "bpmn_tokens_instance_index")
    create index(:tenant_bpmn_tokens, [:instance_id], name: "tenant_bpmn_tokens_instance_index")
  end
end
