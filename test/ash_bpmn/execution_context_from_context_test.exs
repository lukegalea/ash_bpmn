# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExecutionContextFromContextTest do
  @moduledoc """
  `AshBpmn.ExecutionContext.from_context/1` reads a context from an action's context map.
  A missing or unknown value is an error, so a caller can never mistake it for `:live`.
  """

  use ExUnit.Case, async: true

  alias AshBpmn.ExecutionContext

  describe "from_context/1" do
    for context <- [:live, :scenario, :eval, :shadow] do
      test "reads #{context}" do
        assert {:ok, unquote(context)} =
                 ExecutionContext.from_context(%{execution_context: unquote(context)})
      end

      test "reads #{context} from its name, as job args and event metadata hold it" do
        assert {:ok, unquote(context)} =
                 ExecutionContext.from_context(%{
                   execution_context: Atom.to_string(unquote(context))
                 })
      end
    end

    test "a missing value is :missing, never live" do
      assert {:error, :missing} = ExecutionContext.from_context(%{})
      assert {:error, :missing} = ExecutionContext.from_context(%{other: :live})
      assert {:error, :missing} = ExecutionContext.from_context(%{execution_context: nil})
      assert {:error, :missing} = ExecutionContext.from_context(nil)
    end

    test "an unknown value is :unknown, never live" do
      for value <- [:bogus, "bogus", "LIVE", 42, %{}, [:live]] do
        assert {:error, :unknown} = ExecutionContext.from_context(%{execution_context: value})
      end
    end

    test "only the :execution_context atom key is read" do
      assert {:error, :missing} = ExecutionContext.from_context(%{"execution_context" => "live"})
    end
  end
end
