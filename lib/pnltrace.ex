defmodule Pnltrace do
  @moduledoc "Immutable calculation snapshots and checksum-verified replay."
  alias Pnltrace.{Canonical, JSON, Paths, Result, Staging, VerifiedFile}
  @metadata_version 1
  @max_metadata_bytes 16_384

  def capture!(
        input,
        kernel,
        store,
        timeout_ms \\ Pnltrace.Kernel.default_timeout(),
        max_output_bytes \\ Pnltrace.Kernel.default_max_output_bytes()
      ) do
    input = Paths.expand!(input)
    kernel = Paths.expand!(kernel)
    store = Paths.expand!(store)
    canonical = Canonical.normalize_file!(input)
    kernel_hash = file_hash!(kernel)

    Staging.with_directory!(store, ".capture-", false, fn stage ->
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, canonical, [:exclusive])
      result = Pnltrace.Kernel.run!(kernel, input_path, timeout_ms, max_output_bytes)

      unless Canonical.read!(input_path) == canonical,
        do: raise(ArgumentError, "input changed during calculation")

      if file_hash!(kernel) != kernel_hash,
        do: raise(ArgumentError, "kernel changed during calculation")

      parsed = Result.validate!(result, canonical)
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
      publish!(stage, destination, kernel, max_output_bytes)

      id
    end)
  end

  def replay!(
        id,
        kernel,
        store,
        timeout_ms \\ Pnltrace.Kernel.default_timeout(),
        max_output_bytes \\ Pnltrace.Kernel.default_max_output_bytes()
      ) do
    unless sha256?(id), do: raise(ArgumentError, "invalid snapshot ID")
    store = Paths.expand!(store)
    kernel = Paths.expand!(kernel)
    temporary_root = Staging.replay_root!()
    directory = Path.join(store, id)
    {metadata, input, saved, _parsed} = verify!(directory, kernel, max_output_bytes)

    Staging.with_directory!(temporary_root, "pnltrace-replay-", true, fn stage ->
      {result, _parsed} =
        recalculate!(
          stage,
          input,
          metadata,
          kernel,
          timeout_ms,
          max_output_bytes,
          "replay",
          saved
        )

      unless result == saved, do: raise(ArgumentError, "replay differs from saved result")
      saved
    end)
  end

  @doc false
  def snapshot_ids!(store) do
    store
    |> Paths.expand!()
    |> File.ls!()
    |> Enum.filter(&sha256?/1)
    |> Enum.sort()
  end

  @doc false
  def read_snapshot!(id, store, max_output_bytes \\ Pnltrace.Kernel.default_max_output_bytes()) do
    unless sha256?(id), do: raise(ArgumentError, "invalid snapshot ID")
    directory = Path.join(Paths.expand!(store), id)
    {metadata, _input, _saved, parsed} = verify!(directory, nil, max_output_bytes)
    {metadata, parsed}
  end

  @doc false
  def preview_reference!(id, kernel, store, fill_id, price, timeout_ms, max_output_bytes) do
    unless sha256?(id), do: raise(ArgumentError, "invalid snapshot ID")
    directory = Path.join(Paths.expand!(store), id)
    kernel = Paths.expand!(kernel)
    {metadata, input, _saved, parsed} = verify!(directory, nil, max_output_bytes)
    Canonical.require_editable_reference!(metadata["calculation_version"])

    if file_hash!(kernel) != metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel checksum mismatch")

    preview_input = Canonical.replace_reference_price!(input, fill_id, price)

    Staging.with_directory!(Staging.replay_root!(), "pnltrace-preview-", true, fn stage ->
      {_result, preview} =
        recalculate!(
          stage,
          preview_input,
          metadata,
          kernel,
          timeout_ms,
          max_output_bytes,
          "preview"
        )

      Result.validate_reference_shift!(parsed, preview, fill_id, price)
      {metadata, parsed, preview}
    end)
  end

  defp recalculate!(
         stage,
         input,
         metadata,
         kernel,
         timeout_ms,
         max_output_bytes,
         operation,
         validated_result \\ nil
       ) do
    # Run against a private copy of the retained bytes, without exposing the archive path.
    input_path = Path.join(stage, "input.tsv")
    File.write!(input_path, input, [:exclusive])
    result = Pnltrace.Kernel.run!(kernel, input_path, timeout_ms, max_output_bytes)

    # Replay has already independently validated the saved result against these input bytes.
    # Only exact equality lets the rerun share that validation.
    parsed = if result != validated_result, do: Result.validate!(result, input)

    unless Canonical.read!(input_path) == input,
      do: raise(ArgumentError, "input changed during #{operation}")

    if file_hash!(kernel) != metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel changed during #{operation}")

    {result, parsed}
  end

  defp verify!(directory, kernel, max_output_bytes) do
    require_type!(directory, :directory)

    Enum.each(["metadata.json", "input.tsv", "result.json"], fn name ->
      require_type!(Path.join(directory, name), :regular)
    end)

    metadata =
      directory
      |> Path.join("metadata.json")
      |> VerifiedFile.read!(@max_metadata_bytes)
      |> JSON.decode!()

    unless is_map(metadata) and metadata["snapshot_version"] === @metadata_version,
      do: raise(ArgumentError, "unsupported snapshot metadata")

    unless Enum.all?(
             ["snapshot_id", "input_sha256", "kernel_sha256", "result_sha256"],
             &sha256?(metadata[&1])
           ) and utc_timestamp?(metadata["created_at"]),
           do: raise(ArgumentError, "invalid snapshot metadata")

    # Bind metadata to the requested directory before reading ledger or result.
    expected_id =
      snapshot_id(metadata["input_sha256"], metadata["kernel_sha256"], metadata["result_sha256"])

    unless metadata["snapshot_id"] == expected_id and Path.basename(directory) == expected_id,
      do: raise(ArgumentError, "snapshot identity mismatch")

    input =
      VerifiedFile.read!(
        Path.join(directory, "input.tsv"),
        Canonical.max_input_bytes(),
        metadata["input_sha256"]
      )

    result =
      VerifiedFile.read!(
        Path.join(directory, "result.json"),
        max_output_bytes,
        metadata["result_sha256"]
      )

    if kernel != nil and file_hash!(kernel) != metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel checksum mismatch")

    # Both checksums have passed. Normalize and parse only the retained bytes.
    ledger = Canonical.parse_canonical!(input)
    parsed = Result.validate_ledger!(result, ledger)

    unless metadata["calculation_version"] == parsed["calculation_version"],
      do: raise(ArgumentError, "calculation version mismatch")

    {metadata, input, result, parsed}
  end

  defp publish!(stage, destination, kernel, max_output_bytes) do
    # Check existing paths first: POSIX rename can replace an empty directory. Concurrent
    # captures publish complete, nonempty directories, so a competing rename fails safely.
    case File.lstat(destination) do
      {:ok, _} ->
        verify!(destination, kernel, max_output_bytes)

      {:error, :enoent} ->
        case File.rename(stage, destination) do
          :ok ->
            :ok

          {:error, reason} when reason in [:eexist, :enotempty, :eacces] ->
            verify!(destination, kernel, max_output_bytes)

          {:error, reason} ->
            raise File.Error, reason: reason, action: "publish snapshot", path: destination
        end

      {:error, reason} ->
        raise File.Error, reason: reason, action: "publish snapshot", path: destination
    end
  end

  defp require_type!(path, type) do
    case File.lstat!(path) do
      %File.Stat{type: ^type} -> :ok
      _ -> raise ArgumentError, "invalid snapshot path: #{path}"
    end
  end

  defp sha256?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp utc_timestamp?(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> DateTime.to_iso8601(datetime) == value
      _ -> false
    end
  end

  defp utc_timestamp?(_), do: false

  defp snapshot_id(input_hash, kernel_hash, result_hash),
    do:
      hash(
        "pnltrace-snapshot-v1\n" <>
          input_hash <> "\n" <> kernel_hash <> "\n" <> result_hash <> "\n"
      )

  defp file_hash!(path), do: VerifiedFile.hash!(path)
  defp hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
