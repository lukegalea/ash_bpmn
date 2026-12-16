# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.SubjectFieldsTest do
  @moduledoc """
  An exclusion that names a field the subject's resource does not have gets a
  publish-time warning naming the field, wherever a publish knows the subject's
  resource: a subscription's, and a definition's that such a subscription names. A
  field that none of the process's known subject resources has is refused.
  """

  use AshBpmn.DataCase, async: false

  import ExUnit.CaptureLog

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

  describe "refusals/2" do
    test "refuses only a field none of the resources has" do
      graph = Compiler.compile!(review(["subject.created_by_id", "subject.creator_id"]))

      assert [%{field: "creator_id", message: message}] =
               SubjectFields.refusals(graph, [TriggerTest.Claim, TriggerTest.Payout])

      assert message =~ "(TriggerTest.Claim, TriggerTest.Payout)"

      assert [%{field: "created_by_id"}, %{field: "creator_id"}] =
               SubjectFields.refusals(graph, [TriggerTest.Payout])

      assert SubjectFields.refusals(graph, []) == []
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
    test "warns about a field its own subject lacks and another subject has, and publishes" do
      publish_definition!("payout_review", review(["subject.created_by_id"]))
      subscribe!("claim_reviews", "payout_review", %{match_resource: "TriggerTest.Claim"})
      sub = subscribe!("payout_reviews", "payout_review")

      {published, log} = with_log(fn -> Subscription.publish!(sub, engine_scope()) end)

      assert published.status == :published

      assert [%{"path" => "Review_1", "field" => "created_by_id", "message" => message}] =
               published.compiled["warnings"]

      assert message =~ "has no field 'created_by_id'"
      assert log =~ "ash_bpmn subscription payout_reviews"
      assert log =~ "has no field 'created_by_id'"
    end

    test "refuses a field no subject of the process has, naming it" do
      publish_definition!("payout_typo", review(["subject.creator_id"]))
      subscribe!("claim_typos", "payout_typo", %{match_resource: "TriggerTest.Claim"})
      sub = subscribe!("payout_typos", "payout_typo")

      error = assert_raise Ash.Error.Invalid, fn -> Subscription.publish!(sub, engine_scope()) end

      assert Exception.message(error) =~
               "excludes 'subject.creator_id', and no subject resource of this process " <>
                 "has a field 'creator_id'"
    end

    test "records nothing when every field is there" do
      publish_definition!("payout_check", review(["subject.amount"]))
      sub = subscribe!("payout_checks", "payout_check")

      published = Subscription.publish!(sub, engine_scope())

      refute Map.has_key?(published.compiled, "warnings")
    end

    test "records nothing when the subject is not the matched record" do
      publish_definition!("payout_other", review(["subject.created_by_id"]))
      sub = subscribe!("payout_others", "payout_other", %{subject_of: "event.data.payout_id"})

      published = Subscription.publish!(sub, engine_scope())

      refute Map.has_key?(published.compiled, "warnings")
    end
  end

  describe "a definition's publish" do
    test "records the warning for a subject that lacks a field another has, and publishes" do
      subscribe!("late_reviews", "late_review")
      subscribe!("late_claims", "late_review", %{match_resource: "TriggerTest.Claim"})

      draft =
        Definition.create!(
          %{key: "late_review", name: "Late review", xml: review(["subject.created_by_id"])},
          engine_scope()
        )

      {published, log} = with_log(fn -> Definition.publish!(draft, engine_scope()) end)

      assert published.status == :published

      assert [%{"path" => "Review_1", "field" => "created_by_id"}] =
               Enum.filter(published.graph["warnings"], &(&1["field"] == "created_by_id"))

      assert log =~ "ash_bpmn definition late_review"
    end

    test "refuses a field none of the subjects its subscriptions name has" do
      subscribe!("typo_reviews", "typo_review")
      subscribe!("typo_claims", "typo_review", %{match_resource: "TriggerTest.Claim"})

      draft =
        Definition.create!(
          %{key: "typo_review", name: "Typo review", xml: review(["subject.creator_id"])},
          engine_scope()
        )

      error = assert_raise Ash.Error.Invalid, fn -> Definition.publish!(draft, engine_scope()) end

      assert Exception.message(error) =~ "excludes 'subject.creator_id'"
      assert Exception.message(error) =~ "TriggerTest.Claim, TriggerTest.Payout"
    end

    test "records nothing when no subscription says what the subject is" do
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
