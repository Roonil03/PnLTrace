defmodule Pnltrace do
  @moduledoc "Immutable calculation snapshots and checksum-verified replay."
  alias Pnltrace.{Canonical, JSON, Paths, Result, VerifiedFile}
  @metadata_version 1
  @max_metadata_bytes 16_384
  @max_input_bytes 1_048_576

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
    canonical = input |> File.read!() |> Canonical.normalize!()
    kernel_hash = file_hash!(kernel)
    File.mkdir_p!(store)
    stage = temporary_directory!(store, ".capture-")

    try do
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, canonical, [:exclusive])
      result = Pnltrace.Kernel.run!(kernel, input_path, timeout_ms, max_output_bytes)

      unless File.read!(input_path) == canonical,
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
    after
      File.rm_rf!(stage)
    end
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
    temporary_root = Paths.temporary_root!()
    directory = Path.join(store, id)
    {metadata, input, saved} = verify!(directory, kernel, max_output_bytes)
    stage = temporary_directory!(temporary_root, "pnltrace-replay-", true)

    try do
      # Run against the bytes just verified, without exposing the saved input to the executable.
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, input, [:exclusive])
      result = Pnltrace.Kernel.run!(kernel, input_path, timeout_ms, max_output_bytes)
      Result.validate!(result, input)

      unless File.read!(input_path) == input,
        do: raise(ArgumentError, "input changed during replay")

      if file_hash!(kernel) != metadata["kernel_sha256"],
        do: raise(ArgumentError, "kernel changed during replay")

      unless result == saved, do: raise(ArgumentError, "replay differs from saved result")
      saved
    after
      File.rm_rf!(stage)
    end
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
        @max_input_bytes,
        metadata["input_sha256"]
      )

    result =
      VerifiedFile.read!(
        Path.join(directory, "result.json"),
        max_output_bytes,
        metadata["result_sha256"]
      )

    unless file_hash!(kernel) == metadata["kernel_sha256"],
      do: raise(ArgumentError, "kernel checksum mismatch")

    # Both checksums have passed. Normalize and parse only the retained bytes.
    unless input == Canonical.normalize!(input),
      do: raise(ArgumentError, "snapshot input is not canonical")

    parsed = Result.validate!(result, input)

    unless metadata["calculation_version"] == parsed["calculation_version"],
      do: raise(ArgumentError, "calculation version mismatch")

    {metadata, input, result}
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

  defp temporary_directory!(store, prefix, private? \\ false) do
    path = Path.join(store, prefix <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
    File.mkdir!(path)

    try do
      # Replay uses shared temporary storage; preserve capture/store sharing and Windows ACLs.
      if private? and match?({:unix, _}, :os.type()) do
        File.chmod!(path, 0o700)
      end

      path
    rescue
      error ->
        File.rm_rf!(path)
        reraise error, __STACKTRACE__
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
