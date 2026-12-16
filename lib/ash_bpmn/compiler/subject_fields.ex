# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Compiler.SubjectFields do
  @moduledoc """
  Exclusions that name a field the subject's resource does not have.

  A diagram does not say what its subject is: a process learns that when an instance
  starts. So the compiler cannot check an exclusion such as `subject.created_by_id`
  against anything. Two publishes can, because at each the process and the
  resource of its subject meet:

    * a `Subscription` whose subject is the record it matched (`subject_of` is
      `event.record_id`, the default) names the subject's resource in
      `match_resource` and the process in `process_key` or `definition_id`;
    * a `Definition` published while such subscriptions name its key or its id.

  Both record what `warnings/2` returns: the subscription in `compiled["warnings"]`,
  the definition in `graph["warnings"]`, beside the compiler's own warnings. Both
  also log it. A warning does not block either publish.

  Both publishes refuse what `refusals/2` returns: an exclusion whose field none of
  the process's known subject resources has. One process may serve several kinds of
  subject and list the fields of each, so a field one of them lacks is only a
  warning; a field all of them lack is refused, with its name in the message.

  A `who` that begins `subject.` is read as a path into the subject, and only its
  first segment is checked: it must name an attribute, a relationship, a calculation
  or an aggregate of the resource. Every other `who` is left alone, as the
  `AshBpmn.AssignmentResolver` leaves its meaning to the host.
  """

  require Ash.Query

  alias AshBpmn.{DefinitionLoader, Scope}

  @typedoc "A warning, in the compiler's `%{path, message}` shape, with the field it names."
  @type warning :: %{path: String.t(), message: String.t(), field: String.t()}

  @prefix "subject."

  @doc """
  The warnings for `graph`'s user-task exclusions whose `subject.` path names no
  field of `resource`, one per task and field, in node order.
  """
  @spec warnings(map(), module()) :: [warning()]
  def warnings(%{"nodes" => nodes}, resource) when is_map(nodes) and is_atom(resource) do
    nodes
    |> Enum.sort_by(fn {id, _node} -> id end)
    |> Enum.flat_map(fn {id, node} -> node_warnings(id, node, resource) end)
  end

  def warnings(_graph, _resource), do: []

  @doc """
  The resource of a subscription's subject, when the subscription says what it is: a
  message subscription whose subject is the record it matched. `:error` otherwise.
  """
  @spec subject_resource(map()) :: {:ok, module()} | :error
  def subject_resource(%{kind: :message, subject_of: subject_of, match_resource: name})
      when is_binary(subject_of) do
    if String.trim(subject_of) == "event.record_id",
      do: AshBpmn.Resources.Subscription.ResourceName.resolve(name),
      else: :error
  end

  def subject_resource(_subscription), do: :error

  @doc """
  The warnings for a subscription being published: its subject's resource against the
  process it starts (`definition_id`, else what `process_key` resolves to, as a new
  instance would). `[]` when either is not known.
  """
  @spec for_subscription(Ash.Changeset.t()) :: [warning()]
  def for_subscription(%Ash.Changeset{} = changeset) do
    subscription = %{
      kind: Ash.Changeset.get_attribute(changeset, :kind),
      subject_of: Ash.Changeset.get_attribute(changeset, :subject_of),
      match_resource: Ash.Changeset.get_attribute(changeset, :match_resource)
    }

    with :static <- Ash.Changeset.get_attribute(changeset, :route_kind),
         {:ok, resource} <- subject_resource(subscription),
         {:ok, definition_resource} <- sibling(changeset, :definition),
         %{graph: graph} <- started_definition(definition_resource, changeset) do
      warnings(graph, resource)
    else
      _ -> []
    end
  end

  @doc """
  The warnings for a definition being published: its graph against the subject's
  resource of every draft or published subscription that starts it by key or by id.
  `[]` when none says what its subject is.
  """
  @spec for_definition(Ash.Changeset.t()) :: [warning()]
  def for_definition(%Ash.Changeset{} = changeset) do
    case Ash.Changeset.get_attribute(changeset, :graph) do
      graph when is_map(graph) ->
        changeset |> definition_subjects() |> Enum.flat_map(&warnings(graph, &1))

      _ ->
        []
    end
  end

  @doc """
  The exclusions whose `subject.` field none of `resources` has, one per task and
  field. `[]` when `resources` is empty: with no subject known there is nothing to
  check against.
  """
  @spec refusals(map(), [module()]) :: [warning()]
  def refusals(_graph, []), do: []

  def refusals(graph, [first | _] = resources) do
    missing_everywhere =
      resources
      |> Enum.map(fn resource ->
        graph |> warnings(resource) |> MapSet.new(&{&1.path, &1.field})
      end)
      |> Enum.reduce(&MapSet.intersection/2)

    names = Enum.map_join(resources, ", ", &inspect/1)

    graph
    |> warnings(first)
    |> Enum.filter(&MapSet.member?(missing_everywhere, {&1.path, &1.field}))
    |> Enum.map(fn w ->
      %{
        w
        | message:
            "userTask '#{w.path}' excludes 'subject.#{w.field}', and no subject resource " <>
              "of this process has a field '#{w.field}' (#{names})"
      }
    end)
  end

  @doc """
  The subject resources known for the process a subscription being published starts:
  its own, and those of the other draft or published subscriptions that start the
  same process.
  """
  @spec subscription_subjects(Ash.Changeset.t()) :: {map() | nil, [module()]}
  def subscription_subjects(%Ash.Changeset{} = changeset) do
    own = %{
      kind: Ash.Changeset.get_attribute(changeset, :kind),
      subject_of: Ash.Changeset.get_attribute(changeset, :subject_of),
      match_resource: Ash.Changeset.get_attribute(changeset, :match_resource)
    }

    with :static <- Ash.Changeset.get_attribute(changeset, :route_kind),
         {:ok, _resource} <- subject_resource(own),
         {:ok, definition_resource} <- sibling(changeset, :definition),
         %{graph: graph} <- started_definition(definition_resource, changeset) do
      others =
        case starting(
               changeset.resource,
               Ash.Changeset.get_attribute(changeset, :process_key),
               Ash.Changeset.get_attribute(changeset, :definition_id),
               changeset
             ) do
          {:ok, subscriptions} -> subscriptions
          _ -> []
        end

      {graph, resources([own | others])}
    else
      _ -> {nil, []}
    end
  end

  @doc """
  The subject resources known for a definition being published: those of every draft
  or published subscription that starts it by key or by id.
  """
  @spec definition_subjects(Ash.Changeset.t()) :: [module()]
  def definition_subjects(%Ash.Changeset{} = changeset) do
    key = Ash.Changeset.get_attribute(changeset, :key)

    with true <- is_binary(key),
         {:ok, subscription_resource} <- sibling(changeset, :subscription),
         {:ok, subscriptions} <-
           starting(subscription_resource, key, changeset.data.id, changeset) do
      resources(subscriptions)
    else
      _ -> []
    end
  end

  defp resources(subscriptions) do
    subscriptions
    |> Enum.flat_map(fn subscription ->
      case subject_resource(subscription) do
        {:ok, resource} -> [resource]
        :error -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&inspect/1)
  end

  @doc "The warnings as a graph stores them: string keys, as they read back."
  @spec stored([warning()]) :: [map()]
  def stored(warnings) do
    Enum.map(warnings, fn w ->
      %{"path" => w.path, "message" => w.message, "field" => w.field}
    end)
  end

  defp sibling(changeset, kind) do
    case AshBpmn.Resources.for_domain(Ash.Resource.Info.domain(changeset.resource)) do
      {:ok, %{^kind => module}} when not is_nil(module) -> {:ok, module}
      _ -> :error
    end
  end

  defp engine(changeset), do: changeset |> Scope.from_changeset() |> Scope.engine()

  # A warning must never be why a publish fails, so a read that errors is no definition.
  defp started_definition(definition_resource, changeset) do
    case Ash.Changeset.get_attribute(changeset, :definition_id) do
      nil -> resolved(definition_resource, changeset)
      id -> definition_resource |> Ash.get(id, engine(changeset)) |> found()
    end
  end

  defp resolved(definition_resource, changeset) do
    case Ash.Changeset.get_attribute(changeset, :process_key) do
      key when is_binary(key) -> resolved(definition_resource, key, changeset)
      _ -> nil
    end
  end

  # As a new instance of the key would: the configured loader's answer, else the latest
  # published version in the subscription's scope.
  defp resolved(definition_resource, key, changeset) do
    case DefinitionLoader.resolve(definition_resource, key, Scope.from_changeset(changeset)) do
      :default ->
        definition_resource
        |> Ash.Query.for_read(:latest_published, %{key: key})
        |> Ash.read_one(engine(changeset))
        |> found()

      other ->
        found(other)
    end
  end

  defp found({:ok, %{} = definition}), do: definition
  defp found(_other), do: nil

  defp starting(subscription_resource, key, id, changeset) do
    subscription_resource
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      status in [:draft, :published] and route_kind == :static and
        ((not is_nil(^key) and process_key == ^key) or
           (not is_nil(^id) and definition_id == ^id))
    )
    |> Ash.read(engine(changeset))
  end

  defp node_warnings(id, %{"type" => "userTask"} = node, resource) do
    (node["exclusions"] || [])
    |> Enum.flat_map(fn spec -> missing(spec["who"], resource) end)
    |> Enum.uniq()
    |> Enum.map(fn {who, field} ->
      %{
        path: id,
        field: field,
        message:
          "userTask '#{id}' excludes '#{who}', and the subject's resource " <>
            "#{inspect(resource)} has no field '#{field}'"
      }
    end)
  end

  defp node_warnings(_id, _node, _resource), do: []

  defp missing(@prefix <> path = who, resource) do
    field = path |> String.split(".", parts: 2) |> hd() |> String.trim()

    if field != "" and is_nil(Ash.Resource.Info.field(resource, field)),
      do: [{who, field}],
      else: []
  end

  defp missing(_who, _resource), do: []
end
