defmodule Pnltrace do
  @moduledoc "Immutable calculation snapshots and checksum-verified replay."
  alias Pnltrace.{Canonical, JSON}
  @metadata_version 1

  def capture!(input, kernel, store) do
    canonical = input |> File.read!() |> Canonical.normalize!()
    kernel = Path.expand(kernel)
    kernel_hash = file_hash!(kernel)
    File.mkdir_p!(store)

    stage =
      Path.join(store, ".capture-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))

    File.mkdir!(stage)

    try do
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, canonical, [:exclusive])
      result = calculate!(kernel, input_path)

      if file_hash!(kernel) != kernel_hash,
        do: raise(ArgumentError, "kernel changed during calculation")

      parsed = validate_result!(result)
      input_hash = hash(canonical)
      result_hash = hash(result)
      id = snapshot_id(input_hash, kernel_hash, result_hash)

      metadata = %{
        "snapshot_version" => @metadata_version,
        "snapshot_id" => id,
        "input_sha256" => input_hash,
        "kernel_sha256" => kernel_hash,
        "result_sha256" => result_hash,
        "calculation_version" => parsed["calculation_version"],
        "created_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      File.write!(Path.join(stage, "result.json"), result, [:exclusive])
      File.write!(Path.join(stage, "metadata.json"), JSON.encode(metadata) <> "\n", [:exclusive])
      destination = Path.join(store, id)
      # rename is atomic on a single filesystem; an existing snapshot is verified and reused.
      case File.rename(stage, destination) do
        :ok ->
          :ok

        {:error, reason} when reason in [:eexist, :enotempty, :eacces] ->
          if File.dir?(destination),
            do: verify!(destination, kernel),
            else: raise(File.Error, reason: reason, action: "publish snapshot", path: destination)

        {:error, reason} ->
          raise File.Error, reason: reason, action: "publish snapshot", path: destination
      end

      id
    after
      File.rm_rf!(stage)
    end
  end

  def replay!(id, kernel, store) do
    unless Regex.match?(~r/\A[0-9a-f]{64}\z/, id), do: raise(ArgumentError, "invalid snapshot ID")
    directory = Path.join(store, id)
    {metadata, saved} = verify!(directory, kernel)
    result = calculate!(Path.expand(kernel), Path.join(directory, "input.tsv"))
    validate_result!(result)

    if file_hash!(kernel) != metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel changed during replay")

    unless result == saved, do: raise(ArgumentError, "replay differs from saved result")
    result
  end

  defp verify!(directory, kernel) do
    metadata = directory |> Path.join("metadata.json") |> File.read!() |> JSON.decode!()

    unless is_map(metadata) and metadata["snapshot_version"] == @metadata_version,
      do: raise(ArgumentError, "unsupported snapshot metadata")

    input = File.read!(Path.join(directory, "input.tsv"))
    result = File.read!(Path.join(directory, "result.json"))

    unless input == Canonical.normalize!(input),
      do: raise(ArgumentError, "snapshot input is not canonical")

    unless hash(input) == metadata["input_sha256"] and hash(result) == metadata["result_sha256"],
      do: raise(ArgumentError, "snapshot checksum mismatch")

    unless file_hash!(kernel) == metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel checksum mismatch")

    expected_id =
      snapshot_id(metadata["input_sha256"], metadata["kernel_sha256"], metadata["result_sha256"])

    unless metadata["snapshot_id"] == expected_id and Path.basename(directory) == expected_id,
      do: raise(ArgumentError, "snapshot identity mismatch")

    parsed = validate_result!(result)

    unless metadata["calculation_version"] == parsed["calculation_version"],
      do: raise(ArgumentError, "calculation version mismatch")

    {metadata, result}
  end

  defp calculate!(kernel, input) do
    {output, status} = System.cmd(kernel, [Path.expand(input)])
    unless status == 0, do: raise(ArgumentError, "kernel exited with status #{status}")
    output
  end

  defp validate_result!(result) do
    value = JSON.decode!(result)

    unless is_map(value) and is_binary(value["calculation_version"]) and
             value["calculation_version"] != "" and
             Enum.all?(["recorded_pnl", "explained_pnl", "residual"], &is_integer(value[&1])) and
             is_map(value["components"]) and
             Enum.all?(
               ["position_pnl", "signal_pnl", "execution_pnl", "fees", "net_execution_pnl"],
               &is_integer(value["components"][&1])
             ) and
             Enum.all?(["positions", "signals", "fills"], &is_list(value[&1])),
           do: raise(ArgumentError, "invalid kernel result schema")

    unless value["recorded_pnl"] == value["explained_pnl"] + value["residual"],
      do: raise(ArgumentError, "kernel result does not reconcile")

    value
  end

  defp snapshot_id(input_hash, kernel_hash, result_hash),
    do:
      hash(
        "pnltrace-snapshot-v1\n" <>
          input_hash <> "\n" <> kernel_hash <> "\n" <> result_hash <> "\n"
      )

  defp file_hash!(path), do: path |> File.read!() |> hash()
  defp hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
