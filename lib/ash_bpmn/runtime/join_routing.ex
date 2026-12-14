# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.JoinRouting do
  @moduledoc """
  What the one token past a parallel join carries of what its branches carried.

  Each branch has its own `routing`, so a join meets several. Each name is settled by itself,
  over the branches that arrived. A branch that has no value for it has no say.

    1. The branches have the same value: it is kept.
    2. They differ, and one of them changed it since the fork: the changed value is kept.
    3. They differ, and more than one of them changed it, or the value at the fork is not
       known: the token has no value for it, so it reads as null, and the conflict is
       returned for the join's event.

  Which branch arrived last decides nothing: a process would take one way or another by how
  busy the queue was.

  Forks inside a branch are settled first, each against what its own token carried into it.
  The value at a fork is found by following `parent_token_id`. A token past a join, past a
  multi-instance activity, or made before tokens named where they came from names no parent.
  """

  require Ash.Query

  alias AshBpmn.Scope

  @type conflicts :: %{optional(String.t()) => [%{required(String.t()) => term()}]}

  @doc """
  The routing for the token past a join that the tokens `arrived` released, and the conflicts:
  for each name, the value of every branch that had one.
  """
  @spec merge(map(), map(), struct(), [String.t()], Scope.t()) :: {map(), conflicts()}
  def merge(resources, graph, instance, arrived, scope) do
    element_keys = element_keys(graph)

    tokens =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(id in ^arrived)
      |> Ash.Query.sort(:id)
      |> Ash.read!(Scope.engine(scope))
      |> Enum.map(&%{&1 | routing: Map.drop(&1.routing || %{}, element_keys)})

    {routing, conflicting} =
      case tokens |> Enum.map(&{&1.routing, []}) |> settle(:unknown) do
        {_routing, []} = agreed -> agreed
        # Where the branches came from is read only when it has something to decide.
        _differing -> tokens |> paths(resources, instance, scope) |> settle_paths()
      end

    {routing, Map.new(conflicting, &{&1, values(tokens, &1)})}
  end

  defp values(tokens, name) do
    for %{routing: %{^name => value}} = token <- tokens,
        do: %{"token_id" => token.id, "value" => value}
  end

  # A multi-instance activity's key says which element a token runs for, and means nothing past
  # a join. A token that still held one would not fan out at the next activity using the name.
  defp element_keys(graph) do
    for {_id, %{"multi_instance" => %{"as" => as}}} <- graph["nodes"] || %{}, do: as
  end

  # For each token, the ones it came from, the oldest first, and itself.
  defp paths(tokens, resources, instance, scope) do
    known =
      resources.token
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(instance_id == ^instance.id)
      |> Ash.Query.select([:id, :parent_token_id, :routing])
      |> Ash.read!(Scope.engine(scope))
      |> Map.new(&{&1.id, &1})

    Enum.map(tokens, &path(&1, known, []))
  end

  defp path(nil, _known, younger), do: younger

  defp path(token, known, younger),
    do: path(known[token.parent_token_id], known, [token | younger])

  # Paths that start from different tokens have no fork in common that can be found.
  defp settle_paths(paths), do: paths |> by_first() |> Enum.map(&branch/1) |> settle(:unknown)

  defp branch([path]), do: {List.last(path).routing, []}

  defp branch([[token | _] | _] = paths) do
    case paths |> Enum.map(&tl/1) |> by_first() do
      [only] -> branch(only)
      branches -> branches |> Enum.map(&branch/1) |> settle(token.routing || %{})
    end
  end

  defp by_first(paths), do: paths |> Enum.group_by(&hd(&1).id) |> Map.values()

  # One answer from several branches, each its routing and the names already in conflict in it.
  defp settle(branches, at_fork) do
    conflicting = branches |> Enum.flat_map(&elem(&1, 1)) |> Enum.uniq()

    branches
    |> Enum.flat_map(fn {routing, _} -> Map.to_list(routing) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.drop(conflicting)
    |> Enum.reduce({%{}, conflicting}, fn {name, values}, {kept, conflicting} ->
      case settle_value(Enum.uniq(values), values, at_fork, name) do
        {:ok, value} -> {Map.put(kept, name, value), conflicting}
        :conflict -> {kept, [name | conflicting]}
      end
    end)
  end

  defp settle_value([value], _values, _at_fork, _name), do: {:ok, value}
  defp settle_value(_differing, _values, :unknown, _name), do: :conflict

  defp settle_value(_differing, values, at_fork, name) do
    case Enum.reject(values, &(Map.fetch(at_fork, name) == {:ok, &1})) do
      [changed] -> {:ok, changed}
      _several -> :conflict
    end
  end
end
