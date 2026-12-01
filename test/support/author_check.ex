# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Test.AuthorCheck do
  @moduledoc false

  # The test definition resource's host policy, reduced to what the designer's authorization
  # tests need: every actor may do everything, except one that carries `denied:` -- `:all`, or
  # the action names it may not run. Without `denied:` (nil, the system actor, any other
  # actor) this is the `authorize_if always()` bypass it replaced, so nothing else in the
  # suite sees a difference.

  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "the actor is not denied this action"

  @impl true
  def match?(%{denied: :all}, _context, _opts), do: false

  def match?(%{denied: actions}, %{action: %{name: name}}, _opts)
      when is_list(actions),
      do: name not in actions

  def match?(_actor, _context, _opts), do: true
end
