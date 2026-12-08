defmodule Pnltrace.CLI do
  @moduledoc false
  @stdout_chunk_bytes 65_536
  @usage """
  Usage:
    pnltrace capture --input INPUT.tsv --kernel EXECUTABLE [--store snapshots] [--timeout-ms N] [--max-output-bytes N]
    pnltrace replay SNAPSHOT_ID --kernel EXECUTABLE [--store snapshots] [--timeout-ms N] [--max-output-bytes N]
    pnltrace viewer --store SNAPSHOTS --kernel EXECUTABLE [--port N] [--timeout-ms N] [--max-output-bytes N]

  Amounts are integer cents and quantities integer shares. Input format and examples: README.md.
  """
  def main(args) do
    case run(args) do
      {:ok, output} ->
        # Keep result bytes intact regardless of the terminal's locale encoding.
        :ok = :io.setopts(:standard_io, encoding: :latin1)
        write_output(output)

      {:error, message} ->
        IO.puts(:stderr, "pnltrace: " <> message)
        System.halt(1)
    end
  end

  defp write_output(<<chunk::binary-size(@stdout_chunk_bytes), rest::binary>>) do
    with :ok <- IO.binwrite(chunk), do: write_output(rest)
  end

  defp write_output(output), do: IO.binwrite(output)

  def run(["--help"]), do: {:ok, @usage}
  def run(["-h"]), do: {:ok, @usage}

  def run(args) do
    try do
      {options, positional, invalid} =
        OptionParser.parse(args,
          strict: [
            input: [:string, :keep],
            kernel: [:string, :keep],
            store: [:string, :keep],
            port: [:integer, :keep],
            timeout_ms: [:integer, :keep],
            max_output_bytes: [:integer, :keep]
          ]
        )

      if invalid != [] or
           Enum.any?(Keyword.keys(options), &(length(Keyword.get_values(options, &1)) != 1)),
         do: raise(ArgumentError, "invalid or duplicate options\n" <> @usage)

      kernel = required_option!(options, :kernel)

      if positional != ["viewer"] and Keyword.has_key?(options, :port),
        do: raise(ArgumentError, "--port is only available with viewer")

      store = options |> Keyword.get(:store, "snapshots") |> Path.expand()
      timeout_ms = Keyword.get(options, :timeout_ms, Pnltrace.Kernel.default_timeout())

      unless timeout_ms in 1..2_147_483_647,
        do: raise(ArgumentError, "--timeout-ms must be between 1 and 2147483647")

      max_output_bytes =
        Keyword.get(options, :max_output_bytes, Pnltrace.Kernel.default_max_output_bytes())

      unless max_output_bytes in 1..2_147_483_647,
        do: raise(ArgumentError, "--max-output-bytes must be between 1 and 2147483647")

      output =
        case positional do
          ["capture"] ->
            Pnltrace.capture!(
              required_option!(options, :input),
              kernel,
              store,
              timeout_ms,
              max_output_bytes
            ) <>
              "\n"

          ["replay", id] ->
            if Keyword.has_key?(options, :input),
              do: raise(ArgumentError, "replay does not accept --input")

            Pnltrace.replay!(id, kernel, store, timeout_ms, max_output_bytes)

          ["viewer"] ->
            if Keyword.has_key?(options, :input),
              do: raise(ArgumentError, "viewer does not accept --input")

            port = Keyword.get(options, :port, 0)

            unless port in 0..65_535,
              do: raise(ArgumentError, "--port must be between 0 and 65535")

            Pnltrace.Viewer.run!(
              required_option!(options, :store),
              kernel,
              port,
              timeout_ms,
              max_output_bytes
            )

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
