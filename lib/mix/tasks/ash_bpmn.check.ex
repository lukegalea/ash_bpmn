# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshBpmn.Check do
  @shortdoc "state-space check of a BPMN document: deadlock, reachability"

  @moduledoc """
  Compiles a BPMN document and checks its reachable token markings:

      mix ash_bpmn.check FILE.bpmn [--max-states N] [--invariants deadlock,reachability]

  Prints the proof as JSON (`verdict`, `violations` with their `witness`
  traces, `stats`); exits 1 when the verdict is `:violated`, 2 when the
  document does not compile.
  """

  use Mix.Task

  alias AshBpmn.Check

  @impl Mix.Task
  def run(args) do
    {opts, argv, _invalid} =
      OptionParser.parse(
        args,
        strict: [max_states: :integer, invariants: :string],
        default: [max_states: 10_000]
      )

    case argv do
      [path] ->
        xml = File.read!(path)
        proof = Check.check(xml, opts)

        case proof do
          %{verdict: :unknown, stats: %{detail: detail}} ->
            Mix.shell().error(detail)
            exit({:shutdown, 2})

          proof ->
            Mix.shell().info(Jason.encode!(proof, pretty: true))
        end

        if proof.verdict == :violated, do: exit({:shutdown, 1})

      _ ->
        Mix.shell().error("usage: mix ash_bpmn.check FILE.bpmn [--max-states N]")
        exit({:shutdown, 2})
    end
  end

  defp invariants(nil), do: nil

  defp invariants(text) do
    text
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.to_existing_atom/1)
  end

end
