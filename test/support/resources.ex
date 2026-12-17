# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

# Test instantiations of all six BPMN resource macros with permissive policies
# for testing. Each module is owned by Lane A (test/support/**).
# Policies are added after `use` because Elixir `use` does not support `do` blocks.

defmodule AshBpmn.Test.Definition do
  @moduledoc false
  use AshBpmn.Resources.Definition,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo

  # Test-only: the host's own lock, taken with every write. Off unless a test turns it on.
  changes do
    change AshBpmn.Test.Audited, on: [:create, :update, :destroy]
  end

  # Everything, for everyone but an actor marked denied: see `AshBpmn.Test.AuthorCheck`.
  policies do
    bypass AshBpmn.Test.AuthorCheck do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.Instance do
  @moduledoc false
  use AshBpmn.Resources.Instance,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    definition: AshBpmn.Test.Definition

  # Test-only: the host's own lock, taken with every write. Off unless a test turns it on.
  changes do
    change AshBpmn.Test.Audited, on: [:create, :update, :destroy]
  end

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.Token do
  @moduledoc false
  use AshBpmn.Resources.Token,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    instance: AshBpmn.Test.Instance

  # An optimistic lock on every update, as a host's base resource may put on all it makes: the
  # engine must not write a token it read before somebody else's write.
  attributes do
    attribute :lock_version, :integer, allow_nil?: false, default: 1
  end

  changes do
    change AshBpmn.Test.RowVersion, on: [:update]
  end

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.HumanTask do
  @moduledoc false
  use AshBpmn.Resources.HumanTask,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    instance: AshBpmn.Test.Instance,
    token: AshBpmn.Test.Token,
    task_candidate: AshBpmn.Test.TaskCandidate

  # Test-only: the host's own lock, taken with every write. Off unless a test turns it on.
  changes do
    change AshBpmn.Test.Audited, on: [:create, :update, :destroy]
  end

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.TaskCandidate do
  @moduledoc false
  use AshBpmn.Resources.TaskCandidate,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    task: AshBpmn.Test.HumanTask

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.ProcessEvent do
  @moduledoc false
  use AshBpmn.Resources.ProcessEvent,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    instance: AshBpmn.Test.Instance

  # Test-only: lets a test crash a step between two of its writes. See the module.
  changes do
    change AshBpmn.Test.FaultInjection, on: [:create]
  end

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.TimerJob do
  @moduledoc false
  use AshBpmn.Resources.TimerJob,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo,
    instance: AshBpmn.Test.Instance,
    token: AshBpmn.Test.Token,
    task: AshBpmn.Test.HumanTask

  policies do
    bypass do
      authorize_if always()
    end
  end
end

defmodule AshBpmn.Test.Signal do
  @moduledoc false
  use AshBpmn.Resources.Signal,
    domain: AshBpmn.Test.Domain,
    repo: AshBpmn.TestRepo

  policies do
    bypass do
      authorize_if always()
    end
  end
end

# A simple subject resource for engine / approval tests.
# No authorizer — open access in test contexts.
defmodule AshBpmn.Test.Subject do
  @moduledoc false
  use Ash.Resource,
    domain: AshBpmn.Test.Domain,
    primary_read_warning?: false,
    data_layer: AshPostgres.DataLayer

  @ash_bpmn_kind :not_bpmn

  def ash_bpmn_kind, do: @ash_bpmn_kind

  postgres do
    table "bpmn_test_subjects"
    repo AshBpmn.TestRepo
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :amount, :integer do
      default 0
      public? true
    end

    attribute :is_privileged, :boolean do
      default false
      public? true
    end

    # A list of scalars, which is what a multi-instance collection must yield. Deliberately
    # ids rather than embedded records: fanning out records would put business data on N
    # tokens, and each instance is supposed to read its own.
    attribute :property_ids, {:array, :string} do
      default []
      public? true
    end

    attribute :created_by_id, :uuid do
      public? true
    end

    timestamps()
  end

  actions do
    read :read do
      primary? true
      prepare AshBpmn.Test.FailingRead
    end

    create :create do
      accept [:name, :amount, :is_privileged, :created_by_id, :property_ids]
    end

    update :update do
      accept [:name, :amount, :is_privileged, :created_by_id, :property_ids]
    end
  end

  calculations do
    # Exists for the `ash:load` tests, and a calculation is the right shape for them: it is
    # not loaded unless asked for, so the same FEEL expression over it answers null on an
    # undeclared node and a number on a declared one. A plain attribute could not show the
    # difference, because attributes are always there.
    calculate :doubled_amount, :integer, expr(amount * 2)
  end

  code_interface do
    define :create!, action: :create
    define :update!, action: :update
  end
end

defmodule AshBpmn.Test.FixedDefinitionLoader do
  @moduledoc """
  A loader that always returns one particular definition.

  Exists so a test can tell the difference between a viewer that goes through
  `AshBpmn.DefinitionLoader` and one that reads the definition itself. Pointing it
  at a definition the instance is *not* pinned to makes that difference visible
  without needing a second tenant.
  """

  @behaviour AshBpmn.DefinitionLoader

  @impl true
  def load(resource, _definition_id, _instance, _scope) do
    id = Application.get_env(:ash_bpmn, :test_fixed_definition_id)

    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.do_filter(id: id)
    |> Ash.read_one!(authorize?: false)
    |> case do
      nil -> {:error, :not_found}
      definition -> {:ok, definition}
    end
  end
end

defmodule AshBpmn.Test.FailingDefinitionLoader do
  @moduledoc "A loader that never finds anything, for the missing-diagram path."

  @behaviour AshBpmn.DefinitionLoader

  @impl true
  def load(_resource, _definition_id, _instance, _scope), do: {:error, :nope}
end
