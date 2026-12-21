# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.DomainResolverTest do
  @moduledoc """
  `AshBpmn.Runtime.DomainResolver.domain!/0`: the first configured domain that has the six
  core resources.
  """

  use ExUnit.Case, async: true

  alias AshBpmn.Runtime.DomainResolver

  test "is the first configured domain with all six resources, skipping ones without" do
    assert DomainResolver.domain!() == AshBpmn.Test.Domain

    ScopedEnv.Test.put_env(:ash_bpmn, :ash_domains, [
      AshBpmn.ApprovalTestSupport.Domain,
      AshBpmn.TenantTest.Domain,
      AshBpmn.Test.Domain
    ])

    assert DomainResolver.domain!() == AshBpmn.TenantTest.Domain
  end

  test "resolve!/1 with nil takes its resources from that domain" do
    ScopedEnv.Test.put_env(:ash_bpmn, :ash_domains, [AshBpmn.TenantTest.Domain])

    assert DomainResolver.resolve!(nil).instance == AshBpmn.TenantTest.Instance
  end

  test "raises when no configured domain has them" do
    ScopedEnv.Test.put_env(:ash_bpmn, :ash_domains, [AshBpmn.ApprovalTestSupport.Domain])

    assert_raise RuntimeError, ~r/no configured domain has all six/, fn ->
      DomainResolver.domain!()
    end

    assert_raise RuntimeError, ~r/no configured domain has all six/, fn ->
      DomainResolver.resolve!(nil)
    end
  end
end
