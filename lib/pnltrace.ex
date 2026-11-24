defmodule Pnltrace do
  @moduledoc "Immutable calculation snapshots and checksum-verified replay."
  alias Pnltrace.{Canonical, JSON, Result}
  @metadata_version 1

  def capture!(input, kernel, store) do
    canonical = input |> File.read!() |> Canonical.normalize!()
    kernel = Path.expand(kernel)
    kernel_hash = file_hash!(kernel)
    store = Path.expand(store)
    File.mkdir_p!(store)
    stage = temporary_directory!(store, ".capture-")

    try do
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, canonical, [:exclusive])
      result = calculate!(kernel, input_path)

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
      publish!(stage, destination, kernel)

      id
    after
      File.rm_rf!(stage)
    end
  end

  def replay!(id, kernel, store) do
    unless sha256?(id), do: raise(ArgumentError, "invalid snapshot ID")
    store = Path.expand(store)
    kernel = Path.expand(kernel)
    directory = Path.join(store, id)
    {metadata, input, saved} = verify!(directory, kernel)
    stage = temporary_directory!(System.tmp_dir!(), "pnltrace-replay-", true)

    try do
      # Run against the bytes just verified, without exposing the saved input to the executable.
      input_path = Path.join(stage, "input.tsv")
      File.write!(input_path, input, [:exclusive])
      result = calculate!(kernel, input_path)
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

  defp verify!(directory, kernel) do
    require_type!(directory, :directory)

    Enum.each(["metadata.json", "input.tsv", "result.json"], fn name ->
      require_type!(Path.join(directory, name), :regular)
    end)

    metadata = directory |> Path.join("metadata.json") |> File.read!() |> JSON.decode!()

    unless is_map(metadata) and metadata["snapshot_version"] === @metadata_version,
      do: raise(ArgumentError, "unsupported snapshot metadata")

    unless Enum.all?(
             ["snapshot_id", "input_sha256", "kernel_sha256", "result_sha256"],
             &sha256?(metadata[&1])
           ) and utc_timestamp?(metadata["created_at"]),
           do: raise(ArgumentError, "invalid snapshot metadata")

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

    parsed = Result.validate!(result, input)

    unless metadata["calculation_version"] == parsed["calculation_version"],
      do: raise(ArgumentError, "calculation version mismatch")

    {metadata, input, result}
  end

  defp publish!(stage, destination, kernel) do
    # Check existing paths first: POSIX rename can replace an empty directory. Concurrent
    # captures publish complete, nonempty directories, so a competing rename fails safely.
    case File.lstat(destination) do
      {:ok, _} ->
        verify!(destination, kernel)

      {:error, :enoent} ->
        case File.rename(stage, destination) do
          :ok ->
            :ok

          {:error, reason} when reason in [:eexist, :enotempty, :eacces] ->
            verify!(destination, kernel)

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

  defp calculate!(kernel, input) do
    port =
      Port.open({:spawn_executable, String.to_charlist(kernel)}, [
        :binary,
        :use_stdio,
        :exit_status,
        :eof,
        :hide,
        args: [Path.expand(input)]
      ])

    {output, status} =
      try do
        collect_output(port, [], nil, false)
      after
        Port.close(port)
      end

    unless status == 0, do: raise(ArgumentError, "kernel exited with status #{status}")
    output
  end

  defp collect_output(_port, chunks, status, true) when is_integer(status),
    do: {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}

  defp collect_output(port, chunks, status, eof?) do
    # Windows may report process exit before the pipe reader delivers its final data.
    # EOF follows all stdout data; retain both signals regardless of their arrival order.
    receive do
      {^port, {:data, chunk}} -> collect_output(port, [chunk | chunks], status, eof?)
      {^port, {:exit_status, exit_status}} -> collect_output(port, chunks, exit_status, eof?)
      {^port, :eof} -> collect_output(port, chunks, status, true)
    end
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
