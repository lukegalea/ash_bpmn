# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Resources.Definition do
  @moduledoc """
  Resource macro for BPMN process definitions.

  Builds an immutable, versioned definition resource.  The host supplies at
  minimum `domain:` and `repo:` options.

  ## Options

    * `:domain` — **required**.  The Ash domain this resource belongs to.
    * `:repo` — **required**.  The `AshPostgres.Repo` for this resource.
    * `:table` — table name (default `"bpmn_definitions"`).
    * `:tenant?` — set `true` to add `organization_id` multitenancy (default `false`).
    * `:base` — the module to `use` in place of `Ash.Resource`, so the generated
      resource inherits a host application's base resource (ownership, audit,
      soft delete, tenancy, the policy set). See `AshBpmn.Resources.Base`.
    * `:base_opts` — options passed to `:base` verbatim, with `:domain` filled
      in. Ignored unless `:base` is set.
    * `:policies?` — emit the engine bypass policy (default `true`). Setting it
      to `false` hands the host the entire policy set, including whatever the
      engine needs to function. See `AshBpmn.Checks.AshBpmnInteraction`.

  ## Code interfaces (generated on the host module)

    * `publish!/1` — draft → published (errors must be `[]`).
    * `retire!/1` — published → retired.
    * `save_xml!/2` — update XML on a draft definition.
    * `discard!/1` — delete a draft. Refuses anything that is not a draft, at the
      database as well as in validation.
    * `by_key_version/2` — fetch by identity (returns single or `nil`).
    * `latest_published/1` — returns list (callers take `hd/1`).

  ## Host extensions

  Additional DSL blocks (policies, custom validations, etc.) may be added
  **after** the `use` call — the Ash DSL extension processes them normally.
  """

  defmacro __using__(opts) do
    repo = Keyword.fetch!(opts, :repo)
    table = Keyword.get(opts, :table, "bpmn_definitions")
    tenant? = AshBpmn.Resources.Base.own_tenancy?(opts)
    policies? = Keyword.get(opts, :policies?, true)

    base_use = AshBpmn.Resources.Base.use_call(opts)

    quote do
      unquote(base_use)

      @ash_bpmn_kind :definition

      def ash_bpmn_kind, do: @ash_bpmn_kind

      postgres do
        table unquote(table)
        repo unquote(repo)

        custom_indexes do
          index [:key, :status], unique: true, where: "status = 'draft'"
        end
      end

      if unquote(tenant?) do
        multitenancy do
          strategy :attribute
          attribute :organization_id
          global? true
        end
      end

      # The engine's own writes. Without this the resource has an authorizer and
      # -- unless the host adds policies -- no way to satisfy it, which is why
      # every internal call used to pass `authorize?: false`. See
      # `AshBpmn.Checks.AshBpmnInteraction` for what this replaces and what it
      # deliberately does not claim to be.
      if unquote(policies?) do
        policies do
          bypass {AshBpmn.Checks.AshBpmnInteraction,
                  actions: unquote(AshBpmn.Checks.AshBpmnInteraction.engine_actions(:definition))} do
            authorize_if always()
          end
        end
      end

      attributes do
        uuid_primary_key :id

        attribute :key, :string do
          allow_nil? false
          public? true
        end

        attribute :name, :string do
          allow_nil? false
          public? true
        end

        attribute :version, :integer do
          allow_nil? false
          public? true
        end

        attribute :status, :atom do
          constraints one_of: [:draft, :published, :retired]
          default :draft
          allow_nil? false
          public? true
        end

        attribute :xml, :string do
          allow_nil? false
          sensitive? true
        end

        attribute :graph, :map do
          public? true
        end

        attribute :errors, {:array, :map} do
          default []
          public? true
        end

        attribute :content_hash, :string do
          allow_nil? false
          public? true
        end

        if unquote(tenant?) do
          attribute :organization_id, :uuid do
            allow_nil? false
            public? true
            writable? false
          end
        end

        timestamps()
      end

      identities do
        identity :unique_key_version, [:key, :version]
      end

      actions do
        read :read do
          primary? true
        end

        read :latest_published do
          argument :key, :string do
            allow_nil? false
          end

          prepare AshBpmn.Resources.Definition.FilterLatestPublished
        end

        create :create do
          accept [:key, :name, :xml]

          change AshBpmn.Resources.Definition.AssignVersion
          change AshBpmn.Resources.Definition.ComputeHash
          change AshBpmn.Resources.Definition.CompileXml
          validate AshBpmn.Resources.Definition.UniqueDraftCheck
        end

        update :save_xml do
          accept [:xml]
          require_atomic? false

          validate AshBpmn.Resources.Definition.StatusIsDraft
          change AshBpmn.Resources.Definition.ComputeHash
          change AshBpmn.Resources.Definition.CompileXml
        end

        update :publish do
          accept []
          require_atomic? false

          validate AshBpmn.Resources.Definition.StatusIsDraft
          validate AshBpmn.Resources.Definition.ErrorsEmpty
          validate AshBpmn.Resources.Definition.SubjectFieldsExist
          change set_attribute(:status, :published)
          change AshBpmn.Resources.Definition.SubjectFieldWarnings
        end

        update :retire do
          accept []
          require_atomic? false

          validate AshBpmn.Resources.Definition.StatusIsPublished
          change set_attribute(:status, :retired)
        end

        # Abandoning a draft. A published or retired row is never removed: instances pin
        # it for life and it is the record of what ran. Three layers, each for a reason:
        # the validation gives the readable error for a struct that says it is not a
        # draft; `StillDraft` re-reads the row under a lock inside the transaction, so a
        # struct that was a draft when loaded and has been published since is refused
        # *before* anything runs (an event-logging wrapper around the destroy would
        # otherwise record a discard that deleted nothing); and the filter keeps the
        # DELETE itself from ever matching a non-draft row.
        destroy :discard do
          require_atomic? false

          validate AshBpmn.Resources.Definition.StatusIsDraft
          change AshBpmn.Resources.Definition.StillDraft
          change filter(status: :draft)
        end
      end

      code_interface do
        define :create, action: :create
        define :publish, action: :publish
        define :retire, action: :retire
        define :save_xml, action: :save_xml, args: [:xml]
        define :discard, action: :discard
        define :by_key_version, action: :read, get_by: [:key, :version], get?: true
        define :latest_published, action: :latest_published, args: [:key]
      end
    end
  end
end

defmodule AshBpmn.Resources.Definition.FilterLatestPublished do
  @moduledoc false
  use Ash.Resource.Preparation

  require Ash.Query

  @impl true
  def prepare(query, _opts, _context) do
    key = Ash.Query.get_argument(query, :key)

    query
    |> Ash.Query.filter(status == :published)
    |> Ash.Query.filter(key == ^key)
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
  end
end

defmodule AshBpmn.Resources.Definition.AssignVersion do
  @moduledoc false
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    key = Ash.Changeset.get_attribute(changeset, :key)
    resource = changeset.resource

    if is_nil(key) do
      changeset
    else
      max_version = fetch_max_version(resource, key, AshBpmn.Scope.from_changeset(changeset))
      Ash.Changeset.change_attribute(changeset, :version, max_version + 1)
    end
  end

  # Reads the resource it is changing, from inside an action the caller was
  # already authorized for -- so it runs as engine work in the changeset's own
  # tenant, not unauthorized and not globally.
  defp fetch_max_version(resource, key, scope) do
    resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(key == ^key)
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(AshBpmn.Scope.engine(scope))
    |> case do
      nil -> 0
      record -> record.version
    end
  rescue
    _ -> 0
  end
end

defmodule AshBpmn.Resources.Definition.ComputeHash do
  @moduledoc false
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    xml = Ash.Changeset.get_attribute(changeset, :xml)

    if is_nil(xml) do
      changeset
    else
      hash =
        :crypto.hash(:sha256, xml)
        |> Base.encode16(case: :lower)

      Ash.Changeset.change_attribute(changeset, :content_hash, hash)
    end
  end
end

defmodule AshBpmn.Resources.Definition.CompileXml do
  @moduledoc false
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    xml = Ash.Changeset.get_attribute(changeset, :xml)

    if is_nil(xml) do
      changeset
    else
      case AshBpmn.Compiler.compile(xml) do
        {:ok, graph} ->
          changeset
          |> Ash.Changeset.change_attribute(:graph, graph)
          |> Ash.Changeset.change_attribute(:errors, [])

        {:error, compile_errors} ->
          changeset
          |> Ash.Changeset.change_attribute(:graph, nil)
          |> Ash.Changeset.change_attribute(:errors, compile_errors)
      end
    end
  end
end

defmodule AshBpmn.Resources.Definition.SubjectFieldWarnings do
  @moduledoc """
  Records, at publish, the exclusions that name a field the subject's resource does
  not have, for each resource a subscription naming this definition says its
  subject is, in `graph["warnings"]` beside the compiler's own, and logs each. See
  `AshBpmn.Compiler.SubjectFields`. Never refuses the publish.
  """

  use Ash.Resource.Change

  require Logger

  alias AshBpmn.Compiler.SubjectFields

  @impl true
  def change(changeset, _opts, _context) do
    graph = Ash.Changeset.get_attribute(changeset, :graph)

    case SubjectFields.for_definition(changeset) do
      [] ->
        changeset

      warnings when is_map(graph) ->
        key = Ash.Changeset.get_attribute(changeset, :key)
        Enum.each(warnings, &Logger.warning("ash_bpmn definition #{key}: #{&1.message}"))
        stored = SubjectFields.stored(warnings)

        Ash.Changeset.change_attribute(
          changeset,
          :graph,
          Map.update(graph, "warnings", stored, &((&1 || []) ++ stored))
        )

      _warnings ->
        changeset
    end
  end
end

defmodule AshBpmn.Resources.Definition.SubjectFieldsExist do
  @moduledoc """
  Refuses a publish whose exclusions name a `subject.` field that none of the
  subject resources known for this definition has. See
  `AshBpmn.Compiler.SubjectFields.refusals/2`.
  """

  use Ash.Resource.Validation

  alias AshBpmn.Compiler.SubjectFields

  @impl true
  def validate(changeset, _opts, _context) do
    with graph when is_map(graph) <- Ash.Changeset.get_attribute(changeset, :graph),
         [_ | _] = refusals <-
           SubjectFields.refusals(graph, SubjectFields.definition_subjects(changeset)) do
      {:error, field: :graph, message: Enum.map_join(refusals, "; ", & &1.message)}
    else
      _ -> :ok
    end
  end
end

defmodule AshBpmn.Resources.Definition.ErrorsEmpty do
  @moduledoc false
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    errors = Ash.Changeset.get_attribute(changeset, :errors)

    if errors == [] do
      :ok
    else
      {:error, field: :errors, message: "cannot publish a definition with compile errors"}
    end
  end
end

defmodule AshBpmn.Resources.Definition.UniqueDraftCheck do
  @moduledoc false
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    key = Ash.Changeset.get_attribute(changeset, :key)
    resource = changeset.resource

    if is_nil(key) do
      :ok
    else
      scope = AshBpmn.Scope.from_changeset(changeset)

      exists =
        try do
          resource
          |> Ash.Query.for_read(:read)
          |> Ash.Query.filter(key == ^key and status == :draft)
          |> Ash.read_one!(AshBpmn.Scope.engine(scope))
          |> case do
            nil -> false
            _ -> true
          end
        rescue
          _ -> false
        end

      if exists do
        {:error, field: :key, message: "a draft already exists for this key"}
      else
        :ok
      end
    end
  end
end

defmodule AshBpmn.Resources.Definition.StatusIsDraft do
  @moduledoc false
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    status = Ash.Changeset.get_attribute(changeset, :status)

    if status == :draft do
      :ok
    else
      {:error, field: :status, message: "can only perform this action on a draft definition"}
    end
  end
end

defmodule AshBpmn.Resources.Definition.StillDraft do
  @moduledoc false

  # Re-reads the row being discarded, locked, inside the action's transaction, and refuses
  # unless it is still a draft. See the note on the `:discard` action. The host's own lock
  # comes before the row's (`AshBpmn.LockOrder`): publishing the draft takes them that way round.

  use Ash.Resource.Change

  require Ash.Query

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &still_draft/1)
  end

  defp still_draft(changeset) do
    :ok = AshBpmn.LockOrder.host_lock!(changeset.tenant)

    id = changeset.data.id
    opts = AshBpmn.Scope.engine(AshBpmn.Scope.from_changeset(changeset))

    changeset.resource
    |> Ash.Query.for_read(:read, %{}, opts)
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(opts)
    |> case do
      {:ok, %{status: :draft}} ->
        changeset

      {:ok, nil} ->
        Ash.Changeset.add_error(changeset, field: :status, message: "the draft no longer exists")

      {:ok, _not_a_draft} ->
        Ash.Changeset.add_error(changeset,
          field: :status,
          message: "can only perform this action on a draft definition"
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end
end

defmodule AshBpmn.Resources.Definition.StatusIsPublished do
  @moduledoc false
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    status = Ash.Changeset.get_attribute(changeset, :status)

    if status == :published do
      :ok
    else
      {:error, field: :status, message: "can only retire a published definition"}
    end
  end
end
