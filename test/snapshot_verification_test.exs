defmodule Pnltrace.SnapshotVerificationTest do
  use ExUnit.Case, async: true
  alias Pnltrace.JSON

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-verification-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory}
  end

  test "bounds metadata before decoding it", %{directory: directory} do
    snapshot = snapshot!(directory)
    File.write!(Path.join(snapshot.path, "metadata.json"), String.duplicate("[", 16_385))

    assert_raise ArgumentError, "snapshot metadata.json exceeds 16384 bytes", fn ->
      replay!(snapshot)
    end
  end

  test "rejects the requested identity before reading archive data", %{directory: directory} do
    snapshot = snapshot!(directory)
    other_id = String.duplicate("0", 64)
    File.rename!(snapshot.path, Path.join(snapshot.store, other_id))
    File.write!(Path.join([snapshot.store, other_id, "input.tsv"]), <<255>>)

    assert_raise ArgumentError, "snapshot identity mismatch", fn ->
      replay!(%{snapshot | id: other_id}, 1)
    end
  end

  test "changed ledger bytes fail their checksum before normalization", %{directory: directory} do
    snapshot = snapshot!(directory)
    File.write!(Path.join(snapshot.path, "input.tsv"), <<255>>)
    assert_raise ArgumentError, "snapshot checksum mismatch", fn -> replay!(snapshot) end
  end

  test "both data checksums pass before ledger normalization or result parsing", %{
    directory: directory
  } do
    snapshot = snapshot!(directory, "V\t1\t+0\n")
    File.write!(Path.join(snapshot.path, "result.json"), "{")
    assert_raise ArgumentError, "snapshot checksum mismatch", fn -> replay!(snapshot) end
  end

  test "counts saved result bytes against the configured stdout budget", %{directory: directory} do
    snapshot = snapshot!(directory, "V\t1\t0\n", String.duplicate("[", 33))

    assert_raise ArgumentError, "snapshot result.json exceeds 32 bytes", fn ->
      replay!(snapshot, 32)
    end
  end

  test "bounds an enlarged ledger before parsing", %{directory: directory} do
    snapshot = snapshot!(directory)
    maximum = Pnltrace.Canonical.max_input_bytes()

    File.open!(Path.join(snapshot.path, "input.tsv"), [:write, :binary], fn file ->
      :file.position(file, maximum)
      IO.binwrite(file, "x")
    end)

    assert_raise ArgumentError, "snapshot input.tsv exceeds #{maximum} bytes", fn ->
      replay!(snapshot)
    end
  end

  @tag :integration
  test "duplicate capture verifies the archived result with the caller's output budget", %{
    directory: directory
  } do
    kernel = System.get_env("PNLTRACE_KERNEL") || raise "set PNLTRACE_KERNEL"
    input = Path.expand("examples/trades.tsv")
    store = Path.join(directory, "snapshots")
    id = Pnltrace.capture!(input, kernel, store)
    result_path = Path.join([store, id, "result.json"])
    saved = File.read!(result_path)
    maximum = byte_size(saved)

    assert Pnltrace.capture!(input, kernel, store, 5_000, maximum) == id
    assert Pnltrace.replay!(id, kernel, store, 5_000, maximum) == saved
    File.write!(result_path, saved <> " ")

    assert_raise ArgumentError, "snapshot result.json exceeds #{maximum} bytes", fn ->
      Pnltrace.capture!(input, kernel, store, 5_000, maximum)
    end

    assert File.read!(result_path) == saved <> " "
    assert File.ls!(store) == [id]
  end

  defp replay!(snapshot, maximum \\ Pnltrace.Kernel.default_max_output_bytes()),
    do: Pnltrace.replay!(snapshot.id, snapshot.kernel, snapshot.store, 5_000, maximum)

  defp snapshot!(directory, input \\ "V\t1\t0\n", result \\ "{}") do
    kernel = Path.join(directory, "trusted-kernel")
    File.write!(kernel, "caller-selected executable; failing verification must never launch it")
    digests = Enum.map([input, File.read!(kernel), result], &hash/1)
    [input_hash, kernel_hash, result_hash] = digests
    id = hash(Enum.join(["pnltrace-snapshot-v1" | digests], "\n") <> "\n")
    store = Path.join(directory, "snapshots")
    path = Path.join(store, id)
    File.mkdir_p!(path)
    File.write!(Path.join(path, "input.tsv"), input)
    File.write!(Path.join(path, "result.json"), result)

    metadata = %{
      "snapshot_version" => 1,
      "snapshot_id" => id,
      "input_sha256" => input_hash,
      "kernel_sha256" => kernel_hash,
      "result_sha256" => result_hash,
      "calculation_version" => "1",
      "created_at" => "2026-01-01T00:00:00Z"
    }

    File.write!(Path.join(path, "metadata.json"), JSON.encode(metadata))
    %{id: id, kernel: kernel, store: store, path: path}
  end

  defp hash(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
