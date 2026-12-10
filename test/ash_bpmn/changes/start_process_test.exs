# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Changes.StartProcessTest do
  @moduledoc """
  `AshBpmn.Changes.StartProcess`: a record and its process commit together or not at all.

  The refusals come first in each group, because they are the point: an unpublished key, an
  execution context that is not one of the four, a tenant the resources refuse, and a failure
  after the start must each leave no instance, token or event behind.
  """

  # async: false, because the invoker's call log is one global ETS table, and the tenant tests
  # replace the `:ash_domains` application env for their own duration.
  use AshBpmn.DataCase, async: false

  alias AshBpmn.Changes.StartProcess
  alias AshBpmn.Scope
  alias AshBpmn.StartProcessSupport.{Subject, TenantSubject}
  alias AshBpmn.Test.{Definition, Instance, Invoker, ProcessEvent, Token}

  @process "start_process.test"
  @acme Ecto.UUID.generate()
  @globex Ecto.UUID.generate()

  setup do
    Invoker.clear_calls()
    AshBpmn.StartProcessSupport.ensure_tables!()
    publish!(Definition, @process, %{})
    :ok
  end

  describe "process:" do
    test "starts the published process with the record as its subject" do
      subject = Subject.open!(%{name: "a"})

      assert [instance] = instances()
      assert instance.process_key == @process
      assert instance.subject_id == subject.id
      assert instance.subject_type == to_string(Subject)
    end

    test "an unpublished key fails the action with a message naming it, and writes nothing" do
      assert {:error, error} = Subject.open_unpublished(%{name: "a"})

      assert Exception.message(error) =~ "start_process.unpublished"
      assert subjects() == []
      assert_nothing_started()
    end

    test "init/1 refuses a missing or blank key" do
      assert {:error, message} = StartProcess.init(execution_context: :live)
      assert message =~ "needs :process"

      assert {:error, message} = StartProcess.init(process: "", execution_context: :live)
      assert message =~ "needs :process"

      assert {:error, message} = StartProcess.init(process: :tendering, execution_context: :live)
      assert message =~ ":tendering"
    end
  end

  describe "correlation:" do
    test "the attribute's value becomes the instance's correlation id" do
      Subject.open!(%{name: "a", ocid: "ocds-123"})

      assert [%{correlation_id: "ocds-123"}] = instances()
    end

    test "a nil attribute, or no option, leaves the correlation id empty" do
      Subject.open!(%{name: "a", ocid: nil})
      Subject.open_defaults!(%{name: "b", ocid: "ignored"})

      assert [nil, nil] = instances() |> Enum.map(& &1.correlation_id)
    end

    test "init/1 refuses a correlation that is not an attribute name" do
      assert {:error, message} =
               StartProcess.init(process: "p", correlation: "ocid", execution_context: :live)

      assert message =~ ":correlation"
    end
  end

  describe "started_by:" do
    test "the attribute's value is who is accountable, whatever the actor" do
      person = Ash.UUID.generate()
      Subject.open!(%{name: "a", opened_by_id: person}, actor: %{id: Ash.UUID.generate()})

      assert [%{started_by_id: ^person}] = instances()
    end

    test "without the option, or with a nil attribute, it defaults to the actor's id" do
      actor_id = Ash.UUID.generate()
      Subject.open_defaults!(%{name: "a"}, actor: %{id: actor_id})
      Subject.open!(%{name: "b", opened_by_id: nil}, actor: %{id: actor_id})

      assert [^actor_id, ^actor_id] = instances() |> Enum.map(& &1.started_by_id)
    end

    test "with no actor, or an actor that has no id, nobody is named" do
      Subject.open_defaults!(%{name: "a"})
      Subject.open_defaults!(%{name: "b"}, actor: AshBpmn.SystemActor.engine())

      assert [nil, nil] = instances() |> Enum.map(& &1.started_by_id)
    end

    test "init/1 refuses a started_by that is not an attribute name" do
      assert {:error, message} =
               StartProcess.init(process: "p", started_by: "x", execution_context: :live)

      assert message =~ ":started_by"
    end
  end

  describe "execution_context:" do
    test "the explicit value is the instance's, and a live one does its work" do
      Subject.open!(%{name: "a"})

      assert [%{execution_context: :live}] = instances()
      assert [{_, "do_something", _}] = Invoker.recorded_calls()
    end

    test "any of the four may be the explicit value" do
      Subject.open_shadow!(%{name: "a"})

      assert [%{execution_context: :shadow}] = instances()
    end

    test "the action's own context wins over the option, and a scenario does no live work" do
      Subject.open!(%{name: "a"}, context: %{execution_context: :scenario})

      assert [%{execution_context: :scenario}] = instances()
      assert Invoker.recorded_calls() == []
    end

    test "a context value that is not one of the four fails the action, never going live" do
      for bogus <- [:bogus, "bogus", 42] do
        assert {:error, error} = Subject.open(%{name: "a"}, context: %{execution_context: bogus})
        assert Exception.message(error) =~ "execution context"
      end

      assert subjects() == []
      assert_nothing_started()
      assert Invoker.recorded_calls() == []
    end

    test "a nil or absent context value falls back to the option" do
      Subject.open!(%{name: "a"}, context: %{execution_context: nil})
      Subject.open!(%{name: "b"}, context: %{other: 1})

      assert [:live, :live] = instances() |> Enum.map(& &1.execution_context)
    end

    test "init/1 requires an explicit one of the four" do
      for options <- [[], [execution_context: nil], [execution_context: :bogus]] do
        assert {:error, message} = StartProcess.init([process: "p"] ++ options)
        assert message =~ "explicit :execution_context"
      end

      assert {:ok, opts} = StartProcess.init(process: "p", execution_context: "shadow")
      assert opts[:execution_context] == :shadow
    end
  end

  describe "tenant" do
    setup do
      put_domains([AshBpmn.TenantTest.Domain])
      publish!(AshBpmn.TenantTest.Definition, @process, %Scope{tenant: @acme})
      :ok
    end

    # `Subject` has no tenant attribute, so the changeset is the only place its tenant can come
    # from. (`TenantSubject` copies the changeset's tenant into its attribute, so a test on it
    # cannot tell the two sources apart.)
    test "comes from the changeset" do
      Subject.open_defaults!(%{name: "a"}, tenant: @acme)

      assert [%{organization_id: @acme}] = tenant_instances(@acme)
    end

    test "comes from the record's tenant attribute when the changeset has none" do
      TenantSubject.open!(%{name: "a", organization_id: @acme})

      assert [%{organization_id: @acme}] = tenant_instances(@acme)
    end

    test "no tenant anywhere fails the action, and the record is not written" do
      assert {:error, _error} = TenantSubject.open(%{name: "a"})

      assert TenantSubject |> Ash.read!(authorize?: false) == []
      assert tenant_instances(@acme) == []
    end

    test "a tenant that has not published the key fails the action naming it" do
      assert {:error, error} = TenantSubject.open(%{name: "a"}, tenant: @globex)

      assert Exception.message(error) =~ @process
      assert TenantSubject |> Ash.read!(authorize?: false) == []
    end
  end

  describe "transaction" do
    test "a failure after the start leaves no instance, token, event or first step" do
      assert {:error, error} = Subject.open_then_fail(%{name: "a"})

      assert Exception.message(error) =~ "refused after the start"
      assert subjects() == []
      assert_nothing_started()
      assert Invoker.recorded_calls() == []
    end

    test "the instance is visible inside the action's transaction, and committed with it" do
      subject = Subject.open_then_probe!(%{name: "a"})

      assert_received {:probe, %{in_transaction?: true, instances: 1}}
      assert [%{subject_id: id}] = instances()
      assert id == subject.id
    end

    test "the first step runs after the action's later hooks, not before them" do
      Subject.open_then_probe!(%{name: "a"})

      assert_received {:probe, %{invoked: 0}}
      assert [{_, "do_something", _}] = Invoker.recorded_calls()
    end

    test "an update starts a process for the updated record" do
      subject = Subject.open_defaults!(%{name: "a"}, context: %{execution_context: :scenario})
      Subject.reopen!(subject, %{name: "b"})

      assert [_, %{execution_context: :live}] = instances()
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp instances do
    Instance
    |> Ash.Query.for_read(:read)
    |> Ash.Query.sort(:inserted_at)
    |> Ash.read!(authorize?: false)
  end

  defp tenant_instances(tenant) do
    AshBpmn.TenantTest.Instance
    |> Ash.Query.for_read(:read)
    |> Ash.read!(Scope.engine(%Scope{tenant: tenant}))
  end

  defp subjects, do: Ash.read!(Subject, authorize?: false)

  defp assert_nothing_started do
    assert instances() == []
    assert Ash.read!(Token, authorize?: false) == []
    assert Ash.read!(ProcessEvent, authorize?: false) == []
  end

  defp publish!(definition, key, %Scope{} = scope) do
    opts = Scope.engine(scope)

    definition
    |> then(& &1.create!(%{key: key, name: key, xml: linear_xml()}, opts))
    |> then(&definition.publish!(&1, opts))
  end

  defp publish!(definition, key, _no_scope) do
    definition.create!(%{key: key, name: key, xml: linear_xml()})
    |> definition.publish!()
  end

  defp linear_xml, do: File.read!("test/fixtures/linear.bpmn")

  defp put_domains(domains) do
    previous = Application.fetch_env!(:ash_bpmn, :ash_domains)
    Application.put_env(:ash_bpmn, :ash_domains, domains)
    on_exit(fn -> Application.put_env(:ash_bpmn, :ash_domains, previous) end)
  end
end
