defmodule Pnltrace.CLI do
  @moduledoc false
  @usage """
  Usage:
    pnltrace capture --input INPUT.tsv --kernel EXECUTABLE [--store snapshots]
    pnltrace replay SNAPSHOT_ID --kernel EXECUTABLE [--store snapshots]

  Amounts are integer cents and quantities integer shares. Input format and examples: README.md.
  """
  def main(args) do
    case run(args) do
      {:ok, output} ->
        IO.write(output)

      {:error, message} ->
        IO.puts(:stderr, "pnltrace: " <> message)
        System.halt(1)
    end
  end

  def run(["--help"]), do: {:ok, @usage}
  def run(["-h"]), do: {:ok, @usage}

  def run(args) do
    try do
      {options, positional, invalid} =
        OptionParser.parse(args,
          strict: [input: [:string, :keep], kernel: [:string, :keep], store: [:string, :keep]]
        )

      if invalid != [] or
           Enum.any?(Keyword.keys(options), &(length(Keyword.get_values(options, &1)) != 1)),
         do: raise(ArgumentError, "invalid or duplicate options\n" <> @usage)

      kernel = required_option!(options, :kernel)
      store = options |> Keyword.get(:store, "snapshots") |> Path.expand()

      output =
        case positional do
          ["capture"] ->
            Pnltrace.capture!(required_option!(options, :input), kernel, store) <> "\n"

          ["replay", id] ->
            if Keyword.has_key?(options, :input),
              do: raise(ArgumentError, "replay does not accept --input")

            Pnltrace.replay!(id, kernel, store)

          _ ->
            raise ArgumentError, @usage
        end

      {:ok, output}
    rescue
      error -> {:error, Exception.message(error)}
    end
  end

  defp required_option!(options, name) do
    case Keyword.fetch(options, name) do
      {:ok, value} -> value
      :error -> raise ArgumentError, "missing required --#{name} option\n" <> @usage
    end
  end
end
