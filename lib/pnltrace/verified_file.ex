defmodule Pnltrace.VerifiedFile do
  @moduledoc false
  @chunk_bytes 65_536

  # Retain the bytes from this one opened descriptor. Parsing must use this
  # return value rather than reopening a pathname after checksum verification.
  def read!(path, maximum, expected_hash \\ nil) do
    unless is_integer(maximum) and maximum in 1..2_147_483_647,
      do: raise(ArgumentError, "snapshot byte limit must be between 1 and 2147483647")

    File.open!(path, [:read, :binary, :raw], fn file ->
      {chunks, digest} = read_chunks!(file, path, maximum, 0, [], :crypto.hash_init(:sha256))

      if expected_hash != nil and digest != expected_hash,
        do: raise(ArgumentError, "snapshot checksum mismatch")

      chunks |> Enum.reverse() |> IO.iodata_to_binary()
    end)
  end

  def hash!(path) do
    File.open!(path, [:read, :binary, :raw], fn file ->
      hash_chunks!(file, :crypto.hash_init(:sha256))
    end)
  end

  defp read_chunks!(file, path, maximum, size, chunks, context) do
    # Read one extra byte to detect growth, including when already at the limit.
    case IO.binread(file, min(@chunk_bytes, maximum - size + 1)) do
      :eof ->
        {chunks, finish(context)}

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read snapshot", path: path

      bytes ->
        size = size + byte_size(bytes)

        if size > maximum,
          do: raise(ArgumentError, "snapshot #{Path.basename(path)} exceeds #{maximum} bytes")

        read_chunks!(
          file,
          path,
          maximum,
          size,
          [bytes | chunks],
          :crypto.hash_update(context, bytes)
        )
    end
  end

  defp hash_chunks!(file, context) do
    case IO.binread(file, @chunk_bytes) do
      :eof -> finish(context)
      {:error, reason} -> raise File.Error, reason: reason, action: "hash kernel"
      bytes -> hash_chunks!(file, :crypto.hash_update(context, bytes))
    end
  end

  defp finish(context), do: context |> :crypto.hash_final() |> Base.encode16(case: :lower)
end
