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

  @tag :integration
  test "captures and replays signed rebates and Unicode ledger identities", %{
    directory: directory
  } do
    kernel = System.get_env("PNLTRACE_KERNEL") || raise "set PNLTRACE_KERNEL"
    input = Path.join(directory, "rebate.tsv")

    File.write!(
      input,
      "V\t1\t+1500\nP\té\"\\\tspace strategy\t信号\t+10\t+10000\t+10100\n" <>
        "T\té\"\\\tspace strategy\t信号\tfill é\t+5\t+10004\t+10000\t-20\n"
    )

    store = Path.join(directory, "snapshots")
    id = Pnltrace.capture!(input, kernel, store)
    result = Pnltrace.replay!(id, kernel, store) |> JSON.decode!()
    assert result["explained_pnl"] == 1500
    assert result["residual"] == 0
    assert result["components"]["fees"] == -20
    assert result["components"]["net_execution_pnl"] == 0
    assert hd(result["positions"])["instrument"] == "é\"\\"
    assert hd(result["fills"])["fill_id"] == "fill é"
  end

  @tag :integration
  @tag skip: match?({:win32, _}, :os.type())
  test "rejects successful wrappers printing stale but valid kernel output", %{
    directory: directory
  } do
    kernel = System.get_env("PNLTRACE_KERNEL") || raise "set PNLTRACE_KERNEL"
    {stale, 0} = System.cmd(kernel, [Path.expand("examples/trades.tsv")])
    saved = Path.join(directory, "stale.json")
    File.write!(saved, stale)
    wrapper = Path.join(directory, "stale-kernel")
    quoted = "'" <> String.replace(saved, "'", "'\\''") <> "'"
    File.write!(wrapper, "#!/bin/sh\ncat " <> quoted <> "\n")
    File.chmod!(wrapper, 0o700)
    input = Path.join(directory, "new.tsv")
    store = Path.join(directory, "snapshots")

    for ledger <- [
          "V\t1\t0\n",
          "V\t1\t1460\n",
          File.read!("examples/trades.tsv") |> String.replace("ACME", "OTHER")
        ] do
      File.write!(input, ledger)
      assert_raise ArgumentError, fn -> Pnltrace.capture!(input, wrapper, store) end
      assert File.ls!(store) == []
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
