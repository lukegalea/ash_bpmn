# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ActionInvoker do
  @moduledoc """
  Behaviour for invoking service-task and send-task actions.

  The host application implements this to translate an opaque action string
  (from BPMN taskConfig or `RequireApproval` on_complete) into actual work.

  ## Callback

    * `invoke/2` — invoke the named action with the given context.

  ## The context

  The context is a map whose keys depend on the path that calls it — read it
  with `ctx[:key]`, never by pattern-matching a fixed shape:

    * from the interpreter (a `serviceTask` or `sendTask` node): `:instance`,
      `:token`, `:subject`, `:assigns`, `:scope`, `:actor`, `:tenant`,
      `:inputs`, `:invocation_key` and `:execution_context`. `:inputs` holds the
      node's declared `ash:inputs` already evaluated through FEEL — a map of input
      name to value, empty when the node declares none. `:invocation_key` is
      `{instance_id, token_id, node_id}`; see below.
    * from the standalone approval path (`AshBpmn.decide/2`): `:subject`,
      `:actor`, `:instance`, `:task`, `:assigns` and `:execution_context`.

  ## Only live work reaches the invoker

  `invoke/2` is called only for `:live` work, and `ctx[:execution_context]` says so: it is
  always `:live` (see `AshBpmn.ExecutionContext`). An instance in `:scenario`, `:eval` or
  `:shadow` does not call the invoker. Its task answers from the `ash:stub` the process
  declares for it, recorded as `:action_simulated`:

  ```xml
  <bpmn:serviceTask id="Charge">
    <bpmn:extensionElements>
      <ash:taskConfig action="charge_card"/>
      <ash:stub>
        <ash:output name="approved" from="true"/>
      </ash:stub>
    </bpmn:extensionElements>
  </bpmn:serviceTask>
  ```

  Each `ash:output` is FEEL over the same context as the inputs, and its value is promoted
  exactly as an invoker's result would be. A task with no stub is refused outside `:live`
  (`AshBpmn.EffectRefused`), and so is any task whose instance's context is missing, unknown
  or unreadable: the instance fails at the task without a retry. A host passes
  `execution_context: :live` to `AshBpmn.start_instance/2` wherever it starts real work.

  Keys a caller did not supply are absent rather than nil, so `ctx[:key]`
  returns nil for each of them.

  ## Idempotency and the invocation key

  An advance job runs at least once, so `invoke/2` can be called again for work
  it already did: an Oban retry, a claim taken back from a worker presumed dead,
  an operator's `AshBpmn.retry_instance/2`. Every one of those re-runs the same
  token, so `ctx[:invocation_key]` — `{instance_id, token_id, node_id}` — is the
  same each time. The next execution of the node (a loop back to it, another
  instance of a multi-instance activity) runs a different token and so has a
  different key. Record what an invocation did under its key, and when the key
  comes back return the recorded result instead of doing the work again.

  The standalone approval path has no token, and so no key.

  ## Business errors

  Return `{:error, {:bpmn_error, code, details}}` when the action's answer is a modelled
  failure rather than a fault: "the insurer declined the claim", not "the insurer's API timed
  out". `code` is a string (an atom is read as its name); `details` is a map, recorded,
  bounded, on the event that says what was caught.

  An error boundary on the service or send task whose `bpmn:error` has that `errorCode`
  catches it: the task is interrupted and the process leaves by the boundary's flow, with no
  retry. No boundary catching it is an unhandled error, and the instance fails at the task at
  once, with an `:action_failed` event whose reason is `"unhandled_error"`; retrying an answer
  gets the same answer, so it is not retried. Any other `{:error, term}` is a fault, as
  before: retried, then failed after `max_attempts`.

  An `ash:call` callable throws the same error as an `AshBpmn.BpmnError`, because an Ash
  action's error has to be an Ash error.

  Record a business error under the invocation key like any other result: a redelivery that
  returns it again is caught the same way.

  Optionally, the module may also export `exists?(action :: String.t()) ::
  boolean`. When it does, the compiler asks it at publish time whether every
  service/send task's action actually exists — the same publish-time promise
  the decision resolver's `exists?/1` makes. The export is voluntary: without
  it, invoking remains the only contract.
  """

  @typedoc "A business error for an error boundary to catch. See \"Business errors\" above."
  @type bpmn_error :: {:bpmn_error, code :: String.t() | atom(), details :: map()}

  @doc "Invokes a named action with the given context."
  @callback invoke(action :: String.t(), ctx :: map()) ::
              :ok | {:ok, map()} | {:error, bpmn_error()} | {:error, term()}
end
