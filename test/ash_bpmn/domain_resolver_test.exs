# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.DomainResolverTest do
  @moduledoc """
  `AshBpmn.Runtime.DomainResolver.domain!/0`: the first configured domain that has the six
  core resources.
  """

  # async: false, because the test replaces the `:ash_domains` application env.
  use ExUnit.Case, async: false

  alias AshBpmn.Runtime.DomainResolver

  setup do
    previous = Application.fetch_env!(:ash_bpmn, :ash_domains)
    on_exit(fn -> Application.put_env(:ash_bpmn, :ash_domains, previous) end)
  end

  test "is the first configured domain with all six resources, skipping ones without" do
    assert DomainResolver.domain!() == AshBpmn.Test.Domain

    Application.put_env(:ash_bpmn, :ash_domains, [
      AshBpmn.ApprovalTestSupport.Domain,
      AshBpmn.TenantTest.Domain,
      AshBpmn.Test.Domain
    ])

    assert DomainResolver.domain!() == AshBpmn.TenantTest.Domain
  end

  test "resolve!/1 with nil takes its resources from that domain" do
    Application.put_env(:ash_bpmn, :ash_domains, [AshBpmn.TenantTest.Domain])

    assert DomainResolver.resolve!(nil).instance == AshBpmn.TenantTest.Instance
  end

  test "raises when no configured domain has them" do
    Application.put_env(:ash_bpmn, :ash_domains, [AshBpmn.ApprovalTestSupport.Domain])

    assert_raise RuntimeError, ~r/no configured domain has all six/, fn ->
      DomainResolver.domain!()
    end

    assert_raise RuntimeError, ~r/no configured domain has all six/, fn ->
      DomainResolver.resolve!(nil)
    end
  end
end
