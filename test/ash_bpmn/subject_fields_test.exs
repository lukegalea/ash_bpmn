# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SubjectFieldsTest do
  @moduledoc """
  An exclusion that names a `subject.` field none of the process's known subject
  resources has is refused at publish, naming the field, wherever a publish knows
  the subject's resource: a subscription's, and a definition's that such a
  subscription names. A field only some of them lack is published.
  """

  # async: false: a test refutes a warning on captured :stderr, which is node-global, so
  # another test printing the same warning would fail it.
  use AshBpmn.DataCase, async: false

  import ExUnit.CaptureIO

  alias AshBpmn.Compiler
  alias AshBpmn.Compiler.SubjectFields
  alias AshBpmn.Scope
  alias AshBpmn.TenantTest.{Definition, Subscription}

  @acme Ecto.UUID.generate()

  setup do
    previous_source = Application.get_env(:ash_bpmn, :event_source)
    Application.put_env(:ash_bpmn, :event_source, TriggerTest.EventSource)

    on_exit(fn ->
      if previous_source,
        do: Application.put_env(:ash_bpmn, :event_source, previous_source),
        else: Application.delete_env(:ash_bpmn, :event_source)
    end)

    :ok
  end

  describe "unknown_fields/2" do
    test "reports only a field none of the resources has" do
      graph = Compiler.compile!(review(["subject.created_by_id", "subject.creator_id"]))

      assert [%{field: "creator_id", message: message}] =
               SubjectFields.unknown_fields(graph, [TriggerTest.Claim, TriggerTest.Payout])

      assert message =~ "excludes 'subject.creator_id'"
      assert message =~ "(TriggerTest.Claim, TriggerTest.Payout)"

      assert [%{field: "created_by_id"}, %{field: "creator_id"}] =
               SubjectFields.unknown_fields(graph, [TriggerTest.Payout])

      assert SubjectFields.unknown_fields(graph, []) == []
    end
  end

  describe "warnings/2" do
    test "names each subject field the resource does not have, and nothing else" do
      graph =
        review(~w(
          subject.created_by_id
          subject.amount
          subject.owner.manager_id
          instance.started_by_id
          decided_by:Review_1
          routing.requested_by_id
        ))
        |> Compiler.compile!()

      assert [
               %{path: "Review_1", field: "created_by_id", message: created_by},
               %{path: "Review_1", field: "owner", message: owner}
             ] = SubjectFields.warnings(graph, TriggerTest.Payout)

      assert created_by =~ "'subject.created_by_id'"
      assert created_by =~ "TriggerTest.Payout has no field 'created_by_id'"
      assert owner =~ "'subject.owner.manager_id'"
    end

    test "a field the resource has gives no warning" do
      graph = Compiler.compile!(review(["subject.amount", "subject.id"]))

      assert SubjectFields.warnings(graph, TriggerTest.Payout) == []
    end

    test "the subject's resource is known only when the subject is the matched record" do
      matched = %{
        kind: :message,
        subject_of: "event.record_id",
        match_resource: "TriggerTest.Payout"
      }

      assert SubjectFields.subject_resource(matched) == {:ok, TriggerTest.Payout}

      assert SubjectFields.subject_resource(%{matched | subject_of: "event.data.payout_id"}) ==
               :error

      assert SubjectFields.subject_resource(%{matched | kind: :signal}) == :error
    end
  end

  describe "a subscription's publish" do
    test "with one subject, refuses a field it does not have, naming it" do
      publish_definition!("payout_review", review(["subject.created_by_id"]))
      sub = subscribe!("payout_reviews", "payout_review")

      error = assert_raise Ash.Error.Invalid, fn -> Subscription.publish!(sub, engine_scope()) end

      assert Exception.message(error) =~
               "excludes 'subject.created_by_id', and no subject resource of this process " <>
                 "has a field 'created_by_id' (TriggerTest.Payout)"
    end

    test "with two subjects, refuses a field neither has, naming both" do
      publish_definition!(
        "claim_review",
        review(["subject.created_by_id", "subject.creator_id"])
      )

      subscribe!("claim_reviews", "claim_review", %{match_resource: "TriggerTest.Claim"})
      sub = subscribe!("claim_payouts", "claim_review")

      error = assert_raise Ash.Error.Invalid, fn -> Subscription.publish!(sub, engine_scope()) end

      assert Exception.message(error) =~ "excludes 'subject.creator_id'"
      assert Exception.message(error) =~ "(TriggerTest.Claim, TriggerTest.Payout)"
      refute Exception.message(error) =~ "'subject.created_by_id'"
    end

    test "with two subjects, a field one of them has is published" do
      publish_definition!("claim_creator", review(["subject.created_by_id"]))
      subscribe!("claim_creators", "claim_creator", %{match_resource: "TriggerTest.Claim"})
      sub = subscribe!("claim_creator_payouts", "claim_creator")

      published = Subscription.publish!(sub, engine_scope())

      assert published.status == :published
    end

    test "publishes when every field is there" do
      publish_definition!("payout_check", review(["subject.amount"]))
      sub = subscribe!("payout_checks", "payout_check")

      # A subscription that names its process by key has no definition id: the
      # check compares only the keys that are set, so Ash has no nil comparison to
      # warn about.
      log =
        capture_io(:stderr, fn ->
          assert Subscription.publish!(sub, engine_scope()).status == :published
        end)

      refute log =~ "Comparing values with `nil`"
    end

    test "publishes when the subject is not the matched record" do
      publish_definition!("payout_other", review(["subject.created_by_id"]))
      sub = subscribe!("payout_others", "payout_other", %{subject_of: "event.data.payout_id"})

      published = Subscription.publish!(sub, engine_scope())

      assert published.status == :published
    end
  end

  describe "a definition's publish" do
    test "refuses a field none of the subjects its subscriptions name has" do
      subscribe!("late_reviews", "late_review")

      draft =
        Definition.create!(
          %{key: "late_review", name: "Late review", xml: review(["subject.created_by_id"])},
          engine_scope()
        )

      error = assert_raise Ash.Error.Invalid, fn -> Definition.publish!(draft, engine_scope()) end

      assert Exception.message(error) =~ "excludes 'subject.created_by_id'"
      assert Exception.message(error) =~ "(TriggerTest.Payout)"
    end

    test "with two subjects, a field one of them has is published" do
      subscribe!("shared_reviews", "shared_review")
      subscribe!("shared_claims", "shared_review", %{match_resource: "TriggerTest.Claim"})

      draft =
        Definition.create!(
          %{key: "shared_review", name: "Shared review", xml: review(["subject.created_by_id"])},
          engine_scope()
        )

      published = Definition.publish!(draft, engine_scope())

      assert published.status == :published
      assert published.graph["warnings"] == []
    end

    test "publishes when no subscription says what the subject is" do
      draft =
        Definition.create!(
          %{key: "lonely_review", name: "Lonely review", xml: review(["subject.created_by_id"])},
          engine_scope()
        )

      published = Definition.publish!(draft, engine_scope())

      assert published.graph["warnings"] == []
    end
  end

  defp engine_scope, do: Scope.engine(%Scope{tenant: @acme})

  defp publish_definition!(key, xml) do
    %{key: key, name: key, xml: xml}
    |> Definition.create!(engine_scope())
    |> Definition.publish!(engine_scope())
  end

  defp subscribe!(key, process_key, overrides \\ %{}) do
    %{
      key: key,
      match_resource: "TriggerTest.Payout",
      match_action_type: :create,
      process_key: process_key
    }
    |> Map.merge(overrides)
    |> Subscription.create!(engine_scope())
  end

  defp review(whos) do
    exclusions = Enum.map_join(whos, "\n", &~s(<ash:exclusion who="#{&1}"/>))

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <bpmn2:definitions xmlns:bpmn2="http://www.omg.org/spec/BPMN/20100524/MODEL"
                       xmlns:ash="https://github.com/lukegalea/ash_bpmn/ns"
                       id="Definitions_review" targetNamespace="https://github.com/lukegalea/ash_bpmn/ns">
      <bpmn2:process id="Process_review" isExecutable="true">
        <bpmn2:startEvent id="Start_1"><bpmn2:outgoing>Flow_1</bpmn2:outgoing></bpmn2:startEvent>
        <bpmn2:userTask id="Review_1" name="Review">
          <bpmn2:extensionElements>
            <ash:taskConfig>
              <ash:candidates><ash:candidate kind="role" of="Reviewer"/></ash:candidates>
              <ash:exclusions>#{exclusions}</ash:exclusions>
              <ash:outcomes><ash:outcome name="approved"/></ash:outcomes>
            </ash:taskConfig>
          </bpmn2:extensionElements>
          <bpmn2:incoming>Flow_1</bpmn2:incoming>
          <bpmn2:outgoing>Flow_2</bpmn2:outgoing>
        </bpmn2:userTask>
        <bpmn2:endEvent id="End_1"><bpmn2:incoming>Flow_2</bpmn2:incoming></bpmn2:endEvent>
        <bpmn2:sequenceFlow id="Flow_1" sourceRef="Start_1" targetRef="Review_1"/>
        <bpmn2:sequenceFlow id="Flow_2" sourceRef="Review_1" targetRef="End_1"/>
      </bpmn2:process>
    </bpmn2:definitions>
    """
  end
end
