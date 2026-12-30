# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshBpmn.Check.Proof do
  @moduledoc """
  What a state-space check of a compiled process graph concluded: `:proved`
  (every invariant held over the whole reachable marking space), `:bounded`
  (the state cap stopped the exploration — never a proof), `:violated` (a
  witness shows a violation), or `:unknown` (the graph could not be checked).
  """
  @derive Jason.Encoder
  defstruct [:verdict, :violations, :stats]

  @type verdict :: :proved | :bounded | :violated | :unknown

  @type violation :: %{
          invariant: :deadlock | :reachability,
          witness: [String.t()],
          detail: String.t()
        }

  # the counters of a checked exploration; `:unknown` carries `:detail` and
  # `:bounded` carries `:reason` instead
  @type stats :: %{
          optional(:states) => non_neg_integer(),
          optional(:edges) => non_neg_integer(),
          optional(:depth) => non_neg_integer(),
          optional(:reason) => atom(),
          optional(:detail) => String.t()
        }

  @type t :: %__MODULE__{
          verdict: verdict(),
          violations: [violation()],
          stats: stats() | nil
        }

  @doc false
  @spec proved(stats()) :: t()
  def proved(stats), do: %__MODULE__{verdict: :proved, violations: [], stats: stats}

  @doc false
  @spec bounded(reason :: atom(), stats()) :: t()
  def bounded(reason, stats),
    do: %__MODULE__{verdict: :bounded, violations: [], stats: Map.put(stats, :reason, reason)}

  @doc false
  @spec violated([violation()], stats()) :: t()
  def violated(violations, stats),
    do: %__MODULE__{verdict: :violated, violations: violations, stats: stats}

  @doc false
  @spec unknown(String.t()) :: t()
  def unknown(detail),
    do: %__MODULE__{verdict: :unknown, violations: [], stats: %{detail: detail}}
end
