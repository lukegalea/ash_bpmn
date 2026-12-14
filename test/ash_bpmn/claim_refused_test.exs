# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ClaimRefusedTest do
  @moduledoc """
  A claim that does not go through, and why it did not.

  Another worker taking the token first is an answer: the job is done. A write the database
  refused is a fault: the token is as it was, and the job has to fail so Oban runs it again.
  The two used to be read alike, and a refused write ended the job with the step never run.

  On committed rows and separate connections, because a statement the database ends takes its
  transaction with it.
  """

  use AshBpmn.CommittedCase, async: false

  require Ash.Query

  alias AshBpmn.Runtime.AdvanceWorker
  alias AshBpmn.Runtime.Oban.TestJobs
  alias AshBpmn.Test.{Definition, Instance, Invoker, ProcessEvent, Subject, Token}

  setup do
    Invoker.set_result(:ok)
    TestJobs.clear()
    on_exit(fn -> Invoker.set_result(:ok) end)

    {instance, token} = waiting_for_its_step!()
    %{instance: instance, token: token}
  end

  describe "a token waiting for its step" do
    test "whose claim the database refuses fails the job, and the retry runs the step", ctx do
      refuse_update_to!("executing")

      assert {:error, %{__exception__: true} = error} = advance(ctx.token, attempt: 1)
      assert Exception.message(error) =~ "refused by the test"

      # As it was: the engine's own budget is not spent by a claim that was never made.
      assert %{status: :active, attempts: 1} = reload(ctx.token)

      allow_updates!()
      assert {:ok, :advanced} = advance(ctx.token, attempt: 2)
      assert reload(ctx.instance).status == :completed
    end

    test "which two workers claim at once goes to one, and the other's job is done", ctx do
      results =
        in_turn(fn -> lock_token!(ctx.token) end, [
          fn -> advance(ctx.token) end,
          fn -> advance(ctx.token) end
        ])

      assert Enum.sort(results) == [{:ok, :advanced}, {:ok, :lost_race}]
      assert [_once] = invocations(ctx.instance)
    end

    test "which is gone by the time the claim is written leaves the job nothing to do", ctx do
      assert [_, {:ok, :lost_race}] =
               in_turn(fn -> lock_token!(ctx.token) end, [
                 fn ->
                   TestRepo.query!("DELETE FROM bpmn_tokens WHERE id = $1", [uuid(ctx.token)])
                 end,
                 fn -> advance(ctx.token) end
               ])
    end

    test "which is cancelled while the claim waits leaves the job nothing to do", ctx do
      assert [{:ok, %{status: :cancelled}}, {:ok, :lost_race}] =
               in_turn(fn -> lock_token!(ctx.token) end, [
                 fn -> AshBpmn.cancel_instance(ctx.instance) end,
                 fn -> advance(ctx.token) end
               ])
    end
  end

  describe "a claim left behind by a worker that died" do
    setup %{token: token} do
      abandon!(token)
      :ok
    end

    test "which the database refuses to hand back fails the job, and the retry takes it", ctx do
      refuse_update_to!("active")

      assert {:error, %{__exception__: true}} = advance(ctx.token, attempt: 2)
      assert %{status: :executing, attempts: 1} = reload(ctx.token)

      allow_updates!()
      assert {:ok, :advanced} = advance(ctx.token, attempt: 3)
      assert reload(ctx.instance).status == :completed
    end

    test "which two retries take back at once goes to one, and the other's job is done", ctx do
      results =
        in_turn(fn -> lock_token!(ctx.token) end, [
          fn -> advance(ctx.token, attempt: 2) end,
          fn -> advance(ctx.token, attempt: 2) end
        ])

      assert Enum.sort(results) == [{:ok, :advanced}, {:ok, :lost_race}]
      assert [_once] = invocations(ctx.instance)
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  # The service fails once, so its token is handed back `:active` with one attempt used.
  defp waiting_for_its_step! do
    key = "refused_#{System.unique_integer([:positive])}"
    xml = File.read!("test/fixtures/linear.bpmn")
    definition = %{key: key, name: key, xml: xml} |> Definition.create!() |> Definition.publish!()

    {:ok, subject} = Subject.create!(%{name: key, amount: 0, is_privileged: false})

    Invoker.set_result({:error, "down"})

    assert_raise RuntimeError, fn ->
      {:error, error} =
        AshBpmn.start_instance(AshBpmn.Test.Domain,
          execution_context: :live,
          definition: definition,
          subject: subject
        )

      raise error
    end

    Invoker.set_result(:ok)

    [instance] = Instance |> Ash.Query.filter(definition_id == ^definition.id) |> Ash.read!()

    [token] =
      Token |> Ash.Query.filter(instance_id == ^instance.id and status == :active) |> Ash.read!()

    {instance, token}
  end

  defp advance(token, opts \\ []) do
    AdvanceWorker.perform(%Oban.Job{
      id: 1,
      attempt: Keyword.get(opts, :attempt, 1),
      max_attempts: 10,
      args: %{
        "instance_id" => token.instance_id,
        "token_id" => token.id,
        "node_id" => token.node_id
      }
    })
  end

  # What a statement timeout or a cancelled backend does to the claim's own UPDATE.
  defp refuse_update_to!(status) do
    TestRepo.query!("""
    CREATE FUNCTION refuse_token_update() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'refused by the test' USING ERRCODE = '57014';
    END $$
    """)

    TestRepo.query!("""
    CREATE TRIGGER refuse_token_update BEFORE UPDATE ON bpmn_tokens
    FOR EACH ROW WHEN (NEW.status = '#{status}') EXECUTE FUNCTION refuse_token_update()
    """)

    on_exit(&allow_updates!/0)
  end

  defp allow_updates!,
    do: TestRepo.query!("DROP FUNCTION IF EXISTS refuse_token_update() CASCADE")

  defp abandon!(token) do
    at = DateTime.add(DateTime.utc_now(), -(AshBpmn.Config.claim_timeout() + 60), :second)

    TestRepo.query!(
      "UPDATE bpmn_tokens SET status = 'executing', updated_at = $1 WHERE id = $2",
      [at, uuid(token)]
    )
  end

  defp lock_token!(token),
    do: TestRepo.query!("SELECT 1 FROM bpmn_tokens WHERE id = $1 FOR UPDATE", [uuid(token)])

  defp invocations(instance) do
    ProcessEvent
    |> Ash.Query.filter(instance_id == ^instance.id and kind == :action_invoked)
    |> Ash.read!()
  end

  defp reload(record), do: Ash.get!(record.__struct__, record.id)
  defp uuid(record), do: Ecto.UUID.dump!(record.id)
end
