# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

import Config

# The test repo. Postgres connection details come from the environment so both
# devenv (dynamic port, read from the cluster's postgresql.conf) and CI (fixed
# port) work without editing this file. Same pattern as ash_strangler.
config :ash_bpmn, AshBpmn.TestRepo,
  hostname: System.get_env("DB_HOST", "localhost"),
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  username: System.get_env("DB_USER", "postgres"),
  password: System.get_env("DB_PASSWORD", "postgres"),
  # MIX_TEST_PARTITION keeps concurrent checkouts sharing one cluster apart.
  database: "ash_bpmn_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: max(System.schedulers_online(), 8)

# Test-support values for the behaviours and domain discovery. A host app sets
# its own; these live here (test-only) so nothing leaks into consuming apps.
config :ash_bpmn,
  assignment_resolver: AshBpmn.Test.Resolver,
  task_notifier: AshBpmn.Test.Notifier,
  action_invoker: AshBpmn.Test.Invoker,
  queue: :bpmn,
  max_attempts: 5

# Flight-view broadcasts. The tests that subscribe start this PubSub themselves
# (web_conn_case, and the flight view tests); every other test runs with no
# PubSub process alive, which is the path `AshBpmn.FlightView.token_moved/2`
# skips on — the suite exercises the no-PubSub configuration on every run.
config :ash_bpmn, pubsub_server: AshBpmn.Web.TestPubSub

# Order matters. `AshBpmn.Runtime.DomainResolver.resolve!/1` falls back to the
# first domain here that has all six resource kinds when a caller does not name
# one, so the tenant-scoped domain goes last: it is reached by name, from the
# `"domain"` key its jobs carry, and never by the fallback. `RuntimeCallablesDomain`
# hosts the `ash:call` engine-test callables; it has no BPMN resources, so the
# fallback skips it, and it is reached only because `ash:call` resolves refs
# against every domain in this list.
config :ash_bpmn,
  ash_domains: [
    AshBpmn.Test.Domain,
    AshBpmn.ApprovalTestSupport.Domain,
    AshBpmn.TenantTest.Domain,
    AshBpmn.Test.RuntimeCallablesDomain,
    # Reached by name only (after the fallback domains): the same tables as
    # `AshBpmn.Test.Domain`, under a host read policy. See test/support/scoped_resources.ex.
    AshBpmn.ScopedTest.Domain
  ]

# The web test endpoint (test/support/web_endpoint.ex). Config lives here —
# not in a compile-time Application.put_env in the module body — because that
# trick only executes on fresh compilation, never from cached beams.
config :ash_bpmn, AshBpmn.Web.TestEndpoint,
  server: false,
  pubsub_server: AshBpmn.Web.TestPubSub,
  secret_key_base: String.duplicate("a", 64),
  live_view: [signing_salt: String.duplicate("b", 32)],
  render_errors: [formats: [html: {AshBpmn.ErrorView, :render, []}], layout: false]

config :ash, :validate_domain_resource_inclusion?, false
config :ash, :validate_domain_config_inclusion?, false
config :ash, disable_async?: true

# Deterministic engine tests: the runtime's Oban shim executes workers inline
# instead of enqueueing. See AshBpmn.Runtime.Oban.
config :ash_bpmn, oban_testing: :inline

# A test changes an :ash_bpmn setting for its own process tree with
# `ScopedEnv.Test.put_env/3`, not `Application.put_env/3`, and can then run async.
config :scoped_env, process_overrides?: true

config :logger, level: :warning
