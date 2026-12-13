# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.LockOrder do
  @moduledoc """
  The order the engine takes its locks in: the host's own first, then the instance, then the
  rows under it.

  A host may take a lock of its own with every write to an engine resource. An audit log
  written in order does: the tenant's lock is taken, the event is written, and then the row.
  The engine locks rows before it writes them, so on such a host one transaction would hold an
  instance and want the host's lock while another, which had already written something, held
  the host's lock and wanted the instance. Postgres ends one of the two (`40P01`).

  A host with such a lock names the function that takes it:

      config :ash_bpmn, host_lock: {MyApp.Audit, :lock!, []}

  It is called as `MyApp.Audit.lock!(tenant)`, with any configured arguments after the
  tenant, inside the transaction and before the engine locks anything. It must take the
  **same lock the host's writes take**, hold it until the transaction ends
  (`pg_advisory_xact_lock`, not a session lock), and allow being taken again by a transaction
  that already holds it. `tenant` is `nil` for a row of no tenant.

  Nothing is configured by default, and then the engine takes no lock but its own.

  ## Where it is taken

    * a step (`AshBpmn.Runtime.Step.transaction/3` with `:lock`): advancing a token,
      completing, claiming or delegating a task, cancelling or restarting an instance, a timer
      firing, a reschedule;
    * a recurring start, before the lock on its key;
    * the trigger sweep and a re-drive, before the tenant's sweep lock;
    * discarding a draft definition, before the draft is read under a lock.

  Writers of one tenant then wait for each other from the start of the step rather than from
  its first audited write. A step holds no lock while the host's own work runs, so that is the
  engine's writes and no more; in the sweep it is one event's matching and start.
  """

  alias AshBpmn.Config

  @doc "Takes the host's lock for `tenant` in the current transaction, if the host has one."
  @spec host_lock!(term()) :: :ok
  def host_lock!(tenant) do
    case Config.host_lock() do
      nil ->
        :ok

      {module, function, args} ->
        apply(module, function, [tenant | args])
        :ok
    end
  end
end
