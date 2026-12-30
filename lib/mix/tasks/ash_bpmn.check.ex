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

    exit_code =
      case argv do
        [path] ->
          xml = File.read!(path)
          opts = [max_states: opts[:max_states], invariants: invariants(opts[:invariants])]
          proof = Check.check(xml, opts)

          print_proof(proof)
          if proof.verdict == :violated, do: 1, else: 0

        _ ->
          Mix.shell().error("usage: mix ash_bpmn.check FILE.bpmn [--max-states N]")
          2
      end

    if exit_code == 0, do: :ok, else: exit({:shutdown, exit_code})
  end

  # the unknown verdict's detail goes to stderr and counts as a compile failure
  defp print_proof(%{verdict: :unknown, stats: %{detail: detail}}) do
    Mix.shell().error(detail)
  end

  defp print_proof(proof) do
    Mix.shell().info(Jason.encode!(proof, pretty: true))
  end

  # nil means the caller passed no restriction: check both invariants, because
  # an explicit `invariants: nil` would defeat Check's Keyword.get default.
  defp invariants(nil), do: [:deadlock, :reachability]

  defp invariants(text) do
    text
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.map(&String.to_existing_atom/1)
  end
end
