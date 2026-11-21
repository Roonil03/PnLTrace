defmodule Pnltrace.SnapshotTest do
  use ExUnit.Case, async: true
  alias Pnltrace.JSON

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-test-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory}
  end

  @tag :integration
  test "captures immutable audited result and replays with selected compiled kernel", %{
    directory: directory
  } do
    kernel =
      System.get_env("PNLTRACE_KERNEL") || raise "set PNLTRACE_KERNEL to run the integration test"

    input = Path.expand("examples/trades.tsv")
    id = Pnltrace.capture!(input, kernel, directory)
    assert id == Pnltrace.capture!(input, kernel, directory)
    snapshot = Path.join(directory, id)
    result = Pnltrace.replay!(id, kernel, directory) |> JSON.decode!()
    assert result["explained_pnl"] == 1460
    assert result["residual"] == 0
    assert result["components"]["position_pnl"] == 1000
    assert result["components"]["signal_pnl"] == 500
    assert result["components"]["execution_pnl"] == -20
    metadata = File.read!(Path.join(snapshot, "metadata.json")) |> JSON.decode!()
    assert metadata["snapshot_id"] == id
    File.write!(Path.join(snapshot, "result.json"), "{}")
    assert_raise ArgumentError, ~r/checksum/, fn -> Pnltrace.replay!(id, kernel, directory) end
  end

  @tag :integration
  test "rejects a substituted executable before execution", %{directory: directory} do
    kernel =
      System.get_env("PNLTRACE_KERNEL") || raise "set PNLTRACE_KERNEL to run the integration test"

    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), kernel, directory)
    other = Path.join(directory, "different-kernel")
    File.write!(other, "this must never execute")

    assert_raise ArgumentError, ~r/kernel checksum/, fn ->
      Pnltrace.replay!(id, other, directory)
    end

    assert_raise ArgumentError, ~r/invalid snapshot ID/, fn ->
      Pnltrace.replay!("../escape", kernel, directory)
    end
  end

  test "CLI reports malformed arguments without a snapshot" do
    assert {:error, _} = Pnltrace.CLI.run(["capture"])

    assert {:error, duplicate_error} =
             Pnltrace.CLI.run(["capture", "--kernel", "a", "--kernel", "b"])

    assert duplicate_error =~ "duplicate options"
    assert {:ok, usage} = Pnltrace.CLI.run(["--help"])
    assert usage =~ "pnltrace capture"
  end
end
