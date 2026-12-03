defmodule Pnltrace.VerifiedFileTest do
  use ExUnit.Case, async: true
  alias Pnltrace.VerifiedFile

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-verified-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{path: Path.join(directory, "input.tsv")}
  end

  test "counts bytes below and at a small limit and rejects one byte over", %{path: path} do
    for size <- [31, 32] do
      bytes = binary_part(:binary.copy(<<0, 255, 13, 10>>, 8), 0, size)
      File.write!(path, bytes)
      assert VerifiedFile.read!(path, 32, hash(bytes)) == bytes
    end

    File.write!(path, :binary.copy("x", 33))

    assert_raise ArgumentError, "snapshot input.tsv exceeds 32 bytes", fn ->
      VerifiedFile.read!(path, 32)
    end
  end

  test "rejects invalid limits before opening files" do
    for limit <- [0, -1, 2_147_483_648, :infinity, "32"] do
      assert_raise ArgumentError, ~r/snapshot byte limit/, fn ->
        VerifiedFile.read!("missing", limit)
      end
    end
  end

  test "hashes multiple chunks and retains the verified bytes after pathname changes", %{
    path: path
  } do
    original = :binary.copy(<<0, 255, 65, 10>>, 32_769)
    File.write!(path, original)
    assert VerifiedFile.hash!(path) == hash(original)
    verified = VerifiedFile.read!(path, byte_size(original), hash(original))
    File.write!(path, "changed after the read")
    assert verified == original

    assert_raise ArgumentError, "snapshot checksum mismatch", fn ->
      VerifiedFile.read!(path, byte_size(original), hash(original))
    end
  end

  defp hash(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
