# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Runtime.DomainResolver do
  @moduledoc """
  Resolves the BPMN resource modules from the configured domains.

  Looks at `config :ash_bpmn, ash_domains: [...]` first, then falls back to the
  application-wide `config :ash, ash_domains: [...]`, and picks the first domain
  that has all six core BPMN resource kinds registered.

  The triggers extension's kinds (`:subscription`, `:cursor`, `:dispatch`) are
  **additive and optional**: `AshBpmn.Resources.for_domain/1` still requires
  only the core six, so a domain without the trigger resources resolves exactly
  as before, with those three keys `nil` in the mapping. The event sweep
  resolves its resources by name, from the domain its job carries, and treats
  `nil` as "not installed" rather than as an error.
  """

  @doc """
  The configured ash domains, in config order.

  `config :ash_bpmn, ash_domains: [...]` first, falling back to the
  application-wide `config :ash, :ash_domains: [...]` — the same lookup
  `resolve!/1` does. This is the allowlist the `ash:call` vocabulary resolves
  callable refs against, at publish time (`AshBpmn.Compiler.Verify`) and at
  execution time (`AshBpmn.Runtime.Interpreter`): a ref that resolves against
  no domain in this list does not exist, because a diagram never contains
  module aliases beyond a configured domain's own name.
  """
  @spec domains() :: [module()]
  def domains do
    # `|| []` rather than the third argument, for the reason `AshBpmn.Config.get/2` exists: a
    # key present with a nil value skips `get_env/3`'s default, and a nil here would fall
    # through the `[]` clause into `domains -> domains` and return nil as the domain list.
    case Application.get_env(:ash_bpmn, :ash_domains) || [] do
      [] -> Application.get_env(:ash, :ash_domains) || []
      domains -> domains
    end
  end

  @doc """
  Returns the resource mapping `%{definition: mod, instance: mod, ...}` or raises.

  With a `domain`, that domain is used directly. This matters more than it looks:
  a background job outlives the request that enqueued it, and without being told
  which domain it belongs to it fell back to *the first configured domain with
  all six resources*. In an application with one BPMN domain that is always the
  right answer; in an application with two it is a coin toss that lands the same
  way every time, so the second domain's instances get advanced against the
  first's tables.

  So every job this package enqueues now carries its domain, and workers pass it
  here. `nil` keeps the old search, which is what the task operations
  (`AshBpmn.complete_task/2`, `claim_task/2`, `delegate_task/2`) and
  `instance_report/2` still rely on: they take no domain.
  """
  @spec resolve!(module() | String.t() | nil) :: map()
  def resolve!(domain \\ nil)

  def resolve!(nil), do: resolve!(domain!())

  def resolve!(domain) when is_binary(domain) do
    resolve!(existing_module!(domain))
  end

  def resolve!(domain) when is_atom(domain) do
    case AshBpmn.Resources.for_domain(domain) do
      {:ok, mapping} ->
        mapping

      {:error, :missing_resources, missing} ->
        raise ArgumentError,
              "ash_bpmn: #{inspect(domain)} is missing #{inspect(missing)}"
    end
  end

  @doc """
  The first configured domain that has all six core BPMN resources, or raises.

  The domain a facade call that is given none runs against: `resolve!/1` with `nil` takes its
  resources from it, and `AshBpmn.Changes.StartProcess` starts its instances in it.
  """
  @spec domain!() :: module()
  def domain! do
    Enum.find(domains(), fn domain ->
      try do
        match?({:ok, _}, AshBpmn.Resources.for_domain(domain))
      rescue
        _ -> false
      end
    end) ||
      raise """
      ash_bpmn: no configured domain has all six BPMN resources.

      Add your BPMN domain to config:

          config :ash_bpmn, ash_domains: [MyApp.Bpmn]
      """
  end

  @doc """
  The domain as a module, whatever shape it arrived in.

  Job args are JSON, so a scope built from them carries the domain as a string. Callers that
  need to hand it to something expecting a module -- `AshBpmn.start_instance/2`, say -- need
  this rather than the raw value, which otherwise fails deep inside Ash with an error that
  reads like Ash's fault.
  """
  @spec module!(module() | String.t() | nil) :: module() | nil
  def module!(nil), do: nil
  def module!(domain) when is_atom(domain), do: domain
  def module!(domain) when is_binary(domain), do: existing_module!(domain)

  # Job args are JSON, so the domain arrives as a string. `to_existing_atom`
  # rather than `to_atom`: the module is compiled into the release running this
  # job, and if it is not -- a stale job naming a domain that has since been
  # deleted -- that should fail loudly rather than leak an atom.
  defp existing_module!(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError ->
      reraise ArgumentError.exception("ash_bpmn: no such domain #{inspect(name)}"),
              __STACKTRACE__
  end
end
