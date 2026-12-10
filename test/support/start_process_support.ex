# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.StartProcessSupport do
  @moduledoc """
  Test support for `AshBpmn.Changes.StartProcess`: two subject resources whose create actions
  start a process, one plain and one tenant-scoped by attribute.

  The BPMN resources are not here. The change starts instances in the first configured domain
  that has them, so a test that needs the tenant-scoped set puts `AshBpmn.TenantTest.Domain`
  first with `config :ash_bpmn, ash_domains:` for its own duration.
  """

  defmodule Domain do
    @moduledoc false
    use Ash.Domain

    resources do
      resource AshBpmn.StartProcessSupport.Subject
      resource AshBpmn.StartProcessSupport.TenantSubject
    end
  end

  # Runs after `StartProcess` in the action's transaction, and reports what it can see there.
  defmodule Probe do
    @moduledoc false
    use Ash.Resource.Change

    require Ash.Query

    @impl true
    def change(changeset, _opts, _context) do
      # The action runs in the caller's process, so the test is `self()`.
      Ash.Changeset.after_action(changeset, fn _changeset, record ->
        send(self(), {:probe, probe(record)})
        {:ok, record}
      end)
    end

    defp probe(record) do
      instances =
        AshBpmn.Test.Instance
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(subject_id == ^record.id)
        |> Ash.read!(authorize?: false)

      %{
        in_transaction?: Ash.DataLayer.in_transaction?(record.__struct__),
        instances: length(instances),
        invoked: length(AshBpmn.Test.Invoker.recorded_calls())
      }
    end
  end

  defmodule Fail do
    @moduledoc false
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context) do
      Ash.Changeset.after_action(changeset, fn _changeset, _record ->
        {:error, Ash.Error.Changes.InvalidChanges.exception(message: "refused after the start")}
      end)
    end
  end

  defmodule Subject do
    @moduledoc false
    use Ash.Resource,
      domain: AshBpmn.StartProcessSupport.Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table "bpmn_start_subjects"
      repo AshBpmn.TestRepo
    end

    attributes do
      uuid_primary_key :id

      attribute :name, :string do
        default "subject"
        public? true
      end

      attribute :ocid, :string, public?: true
      attribute :opened_by_id, :uuid, public?: true

      timestamps()
    end

    actions do
      defaults [:read]

      create :open do
        accept [:name, :ocid, :opened_by_id]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test",
                correlation: :ocid,
                started_by: :opened_by_id,
                execution_context: :live}
      end

      create :open_defaults do
        accept [:name, :ocid, :opened_by_id]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :live}
      end

      create :open_shadow do
        accept [:name]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :shadow}
      end

      create :open_unpublished do
        accept [:name]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.unpublished", execution_context: :live}
      end

      create :open_then_fail do
        accept [:name]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :live}

        change AshBpmn.StartProcessSupport.Fail
      end

      create :open_then_probe do
        accept [:name]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :live}

        change AshBpmn.StartProcessSupport.Probe
      end

      update :reopen do
        accept [:name]
        require_atomic? false

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :live}
      end
    end

    code_interface do
      define :open
      define :open_defaults
      define :open_shadow
      define :open_unpublished
      define :open_then_fail
      define :open_then_probe
      define :reopen
    end
  end

  defmodule TenantSubject do
    @moduledoc false
    use Ash.Resource,
      domain: AshBpmn.StartProcessSupport.Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table "bpmn_start_tenant_subjects"
      repo AshBpmn.TestRepo
    end

    # `global?` so an action may run with no tenant, as a host whose resources are global does.
    multitenancy do
      strategy :attribute
      attribute :organization_id
      global? true
    end

    attributes do
      uuid_primary_key :id
      attribute :name, :string, default: "subject", public?: true
      attribute :organization_id, :uuid, public?: true
      timestamps()
    end

    actions do
      defaults [:read]

      create :open do
        accept [:name, :organization_id]

        change {AshBpmn.Changes.StartProcess,
                process: "start_process.test", execution_context: :live}
      end
    end

    code_interface do
      define :open
    end
  end

  @doc "Ensures the test tables exist via raw SQL."
  def ensure_tables! do
    AshBpmn.TestRepo.query!("""
      CREATE TABLE IF NOT EXISTS bpmn_start_subjects (
        id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
        name text,
        ocid text,
        opened_by_id uuid,
        inserted_at timestamp without time zone NOT NULL DEFAULT now(),
        updated_at timestamp without time zone NOT NULL DEFAULT now()
      )
    """)

    AshBpmn.TestRepo.query!("""
      CREATE TABLE IF NOT EXISTS bpmn_start_tenant_subjects (
        id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
        name text,
        organization_id uuid,
        inserted_at timestamp without time zone NOT NULL DEFAULT now(),
        updated_at timestamp without time zone NOT NULL DEFAULT now()
      )
    """)
  end
end
