# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.ExecutionContext do
  @moduledoc """
  The execution context an instance runs in: `:live`, `:scenario`, `:eval` or `:shadow`.

  Only `:live` work may have effects. A service or send task in any other context does not
  call the host's `AshBpmn.ActionInvoker` or its `ash:call` callable: it answers from the
  `ash:stub` its process declares for it, or it is refused with `AshBpmn.EffectRefused`.

  | Context | What it is |
  |---|---|
  | `:live` | real work, with real effects |
  | `:scenario` | a what-if over a declared hypothetical |
  | `:shadow` | a candidate run beside live work, to compare |
  | `:eval` | a candidate run over fixtures |

  ## Set where a run starts, and inherited

  The context is set by the code that starts the work, never by the process's own data:

    * `AshBpmn.start_instance/2` takes it as `:execution_context`. A host passes `:live` at
      the points where it starts real work.
    * A call activity's child, and a restart's successor, take their instance's context.
    * A signal records the context of the instance that threw it (or the `:execution_context`
      given to `AshBpmn.emit_signal/2`), and an instance it starts takes that.
    * An instance a trigger starts takes the context from the triggering event's metadata,
      at `metadata.execution_context`, which the host stamps on its writes the way it stamps
      the correlation id and the trigger depth.

  ## Never assumed live

  A missing context is not `:live`. Neither is a value outside the four, nor one that cannot
  be read (a field the reader is not allowed to see, a field that was not loaded, no instance
  at all). Each of those refuses an effect, with its own reason, so a host that has not yet
  stamped its starts finds out at the first service task rather than by an effect that should
  not have happened.
  """

  @contexts [:live, :scenario, :eval, :shadow]

  @typedoc "An execution context."
  @type t :: :live | :scenario | :eval | :shadow

  @typedoc "Why a context could not be used."
  @type problem :: :missing | :unknown | :unreadable

  @doc "The four contexts, `:live` first."
  @spec values() :: [t()]
  def values, do: @contexts

  @doc """
  Reads a context from a stored or supplied value.

  An atom must be one of the four; a string must be one of their names (event metadata and
  job args arrive as JSON, so they hold strings). `nil` is `:missing`, anything else
  `:unknown`. A string is matched against the four names, never turned into an atom.
  """
  @spec cast(term()) :: {:ok, t()} | {:error, :missing | :unknown}
  def cast(nil), do: {:error, :missing}
  def cast(context) when context in @contexts, do: {:ok, context}

  def cast(context) when is_binary(context) do
    case Enum.find(@contexts, &(Atom.to_string(&1) == context)) do
      nil -> {:error, :unknown}
      found -> {:ok, found}
    end
  end

  def cast(_context), do: {:error, :unknown}

  @doc """
  The context an action's context map carries, at `:execution_context`.

  Read the way `cast/1` reads a value: a missing key or `nil` is `{:error, :missing}`, and
  anything that is not one of the four is `{:error, :unknown}`. A caller that gets an error
  must not make the work live. A host that stamps its audit writes and a change that starts a
  process read the context through here, so both agree on what counts as one.
  """
  @spec from_context(map() | nil) :: {:ok, t()} | {:error, :missing | :unknown}
  def from_context(%{execution_context: value}), do: cast(value)
  def from_context(_context), do: {:error, :missing}

  @doc """
  The context an instance runs in.

  `:unreadable` when there is no instance, or its `execution_context` is not a value at all:
  `%Ash.NotLoaded{}`, or `%Ash.ForbiddenField{}` because a field policy hides it.
  """
  @spec of(map() | nil) :: {:ok, t()} | {:error, problem()}
  def of(%{execution_context: %_{}}), do: {:error, :unreadable}
  def of(%{execution_context: context}), do: cast(context)
  def of(_instance), do: {:error, :unreadable}

  @doc "A stored or supplied value as a context, or `nil` when it is missing or unknown."
  @spec cast_or_nil(term()) :: t() | nil
  def cast_or_nil(value) do
    case cast(value) do
      {:ok, context} -> context
      {:error, _} -> nil
    end
  end
end
