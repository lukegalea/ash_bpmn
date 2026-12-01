# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Web.TestActors do
  @moduledoc false

  # Who the designer tests act as. A host signs people in and assigns `:current_user` in an
  # `on_mount`; this does the same from a test session key, so a test picks its actor with
  # `Plug.Test.init_test_session(conn, %{"test_actor" => "denied"})`. No key, no actor.

  import Phoenix.Component, only: [assign: 3]

  def on_mount(:default, _params, session, socket) do
    {:cont, assign(socket, :current_user, actor(session["test_actor"]))}
  end

  def actor(nil), do: nil
  def actor("author"), do: %{id: "author"}
  def actor("denied"), do: %{id: "denied", denied: :all}
  def actor("no_publish"), do: %{id: "no_publish", denied: [:publish]}
  def actor("no_discard"), do: %{id: "no_discard", denied: [:discard]}

  # For the designer's `:actor` option: an actor that is not the session's.
  def denied(_socket), do: actor("denied")
end
