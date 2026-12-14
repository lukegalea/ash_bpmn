# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.LiveTokens do
  @moduledoc false

  # Ends the live branches of an instance that is being stopped: cancelled, superseded,
  # restarted, or ended by one of its own branches.
  #
  # The caller is inside a step and holds the instance, which keeps every other step out but not
  # a claim: a worker claims its token before its step, under no lock but the token's own row. So
  # the rows are locked as they are read. A claim in flight commits first and the token is read
  # as that claim left it; a claim that comes later finds the token dead. Read without the lock,
  # a token claimed between the read and the kill was written from a stale copy, which a host
  # whose rows carry an optimistic lock refuses, and the whole stop with it.

  require Ash.Query

  alias AshBpmn.{FlightView, Scope}

  # Every live status. A `:waiting` branch has no job to cancel and no worker to interrupt, so
  # one left out would wait forever on an instance that has ended.
  @live [:active, :executing, :waiting]

  # Kills them and returns them, but for the one named by `:except`.
  @doc false
  @spec kill(map(), map(), Scope.t(), keyword()) :: [map()]
  def kill(resources, instance, scope, opts \\ []) do
    except = opts[:except]

    resources.token
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(instance_id == ^instance.id and status in ^@live)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.read!(Scope.engine(scope))
    |> Enum.reject(&(&1.id == except))
    |> Enum.map(fn token ->
      killed = resources.token.kill!(token, Scope.engine(scope))
      FlightView.token_moved(instance, killed)
      killed
    end)
  end
end
