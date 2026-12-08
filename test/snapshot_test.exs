defmodule Pnltrace.SnapshotTest do
  use ExUnit.Case, async: false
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
    assert Enum.sort(File.ls!(snapshot)) == ["input.tsv", "metadata.json", "result.json"]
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
  test "captures and replays quote evidence without changing the snapshot format", %{
    directory: directory
  } do
    input = Path.join(directory, "quotes.tsv")
    store = Path.join(directory, "snapshots")

    mixed =
      "V\t2\t-2\tUSD\t300\t350\n" <>
        "Q\tA\tmark\t400\t105\tvenue\n" <>
        "T\tA\ts\tg\ttrade\t1\t103\t100\t1\t100\t200\t300\n" <>
        "Q\tA\tarrival\t200\t101\tvenue\n" <>
        "P\tA\ts\tg\t0\t100\t102\n" <>
        "Q\tA\tdecision\t100\t100\tvenue\n"

    File.write!(input, mixed)
    id = Pnltrace.capture!(input, kernel!(), store)
    assert Pnltrace.capture!(input, kernel!(), store) == id
    assert {metadata, value} = Pnltrace.read_snapshot!(id, store)
    assert metadata["snapshot_version"] == 1
    assert metadata["calculation_version"] == "2"
    assert value["explained_pnl"] == -2
    assert value["residual"] == 0
    assert value["execution_attribution"]["decision_to_arrival_pnl"] == -1
    assert value["execution_attribution"]["arrival_to_fill_pnl"] == -2
    assert value["markouts"]["100"]["pnl"] == 2
    assert hd(value["fills"])["arrival_quote"]["quote"]["quote_id"] == "arrival"
    saved = File.read!(Path.join([store, id, "result.json"]))
    assert Pnltrace.replay!(id, kernel!(), store) == saved

    assert_raise ArgumentError, ~r/unavailable for calculation version 2/, fn ->
      Pnltrace.preview_reference!(id, input, store, "trade", 102, 5_000, byte_size(saved))
    end
  end

  @tag :integration
  test "escapes all Bidi_Control characters while retaining decoded identities and RTL letters",
       %{
         directory: directory
       } do
    controls =
      [0x061C, 0x200E, 0x200F] ++ Enum.to_list(0x202A..0x202E) ++ Enum.to_list(0x2066..0x2069)

    rtl = "שלום سلام"
    id = rtl <> "-" <> Enum.map_join(controls, &<<&1::utf8>>) <> "-\"\\"
    input = Path.join(directory, "direction.tsv")

    File.write!(
      input,
      "V\t1\t0\nP\t#{id}\t#{id}\t#{id}\t0\t0\t0\nT\t#{id}\t#{id}\t#{id}\t#{id}\t1\t0\t0\t0\n"
    )

    store = Path.join(directory, "snapshots")
    snapshot = Pnltrace.capture!(input, kernel!(), store)
    saved = File.read!(Path.join([store, snapshot, "result.json"]))

    for code <- controls do
      refute String.contains?(saved, <<code::utf8>>)

      escape =
        "\\u" <>
          (code |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0"))

      assert String.contains?(saved, escape)
    end

    assert String.contains?(saved, rtl)
    decoded = JSON.decode!(saved)

    for collection <- ["positions", "signals", "fills"], field <- ["strategy", "signal"] do
      assert hd(decoded[collection])[field] == id
    end

    assert hd(decoded["positions"])["instrument"] == id
    assert hd(decoded["fills"])["instrument"] == id
    assert hd(decoded["fills"])["fill_id"] == id
    assert Pnltrace.replay!(snapshot, kernel!(), store) == saved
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
    assert {:error, missing_error} = Pnltrace.CLI.run(["capture"])
    assert missing_error =~ "missing required --kernel"

    assert {:error, missing_error} = Pnltrace.CLI.run(["capture", "--kernel", "kernel"])
    assert missing_error =~ "missing required --input"

    assert {:error, duplicate_error} =
             Pnltrace.CLI.run(["capture", "--kernel", "a", "--kernel", "b"])

    assert duplicate_error =~ "duplicate options"
    assert {:ok, usage} = Pnltrace.CLI.run(["--help"])
    assert usage =~ "pnltrace capture"

    for args <- [
          ["capture", "--unknown", "value"],
          ["capture", "--kernel"],
          ["replay", "id", "--kernel", "kernel", "--input", "input"],
          ["capture", "extra", "--kernel", "kernel"]
        ] do
      assert {:error, _} = Pnltrace.CLI.run(args)
    end
  end

  @tag :integration
  test "concurrent capture publishes one complete snapshot and preserves capture time", %{
    directory: store
  } do
    kernel = kernel!()
    input = Path.expand("examples/trades.tsv")

    ids =
      1..12
      |> Task.async_stream(fn _ -> Pnltrace.capture!(input, kernel, store) end,
        max_concurrency: 12,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, id} -> id end)

    assert [id] = Enum.uniq(ids)
    assert File.ls!(store) == [id]
    snapshot = Path.join(store, id)
    metadata_path = Path.join(snapshot, "metadata.json")
    metadata_bytes = File.read!(metadata_path)
    metadata = JSON.decode!(metadata_bytes)
    assert {:ok, _, 0} = DateTime.from_iso8601(metadata["created_at"])
    assert id == Pnltrace.capture!(input, kernel, store)
    assert File.read!(metadata_path) == metadata_bytes
    assert Pnltrace.replay!(id, kernel, store) == File.read!(Path.join(snapshot, "result.json"))
  end

  @tag :integration
  test "concurrent capture drains complete large kernel output before accepting process exit", %{
    directory: directory
  } do
    kernel = kernel!()
    store = Path.join(directory, "large-output-store")
    input = Path.join(directory, "large-input.tsv")

    positions =
      Enum.map_join(1..300, fn i -> "P\tI#{i}\ts\ta\t1\t100\t101\n" end)

    fills =
      Enum.map_join(1..300, fn i -> "T\tI#{i}\ts\ta\tf#{i}\t1\t100\t100\t0\n" end)

    File.write!(input, "V\t1\t600\n" <> positions <> fills)
    id = Pnltrace.capture!(input, kernel, store)
    saved = File.read!(Path.join([store, id, "result.json"]))
    assert byte_size(saved) > 65_536
    parsed = JSON.decode!(saved)
    assert parsed["explained_pnl"] == 600
    assert parsed["residual"] == 0
    assert length(parsed["positions"]) == 300
    assert length(parsed["fills"]) == 300

    for _round <- 1..3 do
      ids =
        1..12
        |> Task.async_stream(fn _ -> Pnltrace.capture!(input, kernel, store) end,
          max_concurrency: 12,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, captured} -> captured end)

      assert Enum.uniq(ids) == [id]
    end

    assert File.ls!(store) == [id]
    assert Pnltrace.replay!(id, kernel, store) == saved
  end

  @tag :integration
  test "kernel calculation failures retain their status and leave no staging files", %{
    directory: directory
  } do
    input = Path.join(directory, "overflow.tsv")
    store = Path.join(directory, "failed-store")
    File.write!(input, "V\t1\t0\nP\tA\ts\ta\t9223372036854775807\t0\t2\n")

    assert_raise ArgumentError, "kernel exited with status 1", fn ->
      Pnltrace.capture!(input, kernel!(), store)
    end

    assert File.ls!(store) == []
  end

  @tag :integration
  test "captures and replays from CJK and accented input, executable and snapshot paths", %{
    directory: directory
  } do
    unicode_roundtrip!(directory, "信号 é")
  end

  @tag :integration
  @tag skip: not Pnltrace.Paths.supported?("😀")
  test "captures and replays from supplementary Unicode paths when the runtime supports them", %{
    directory: directory
  } do
    unicode_roundtrip!(directory, "信号 é 😀")
  end

  defp unicode_roundtrip!(directory, name) do
    unicode = Path.join(directory, name)
    File.mkdir!(unicode)
    executable = if match?({:win32, _}, :os.type()), do: "計算.exe", else: "計算"
    kernel = Path.join(unicode, executable)
    File.cp!(kernel!(), kernel)
    File.chmod!(kernel, 0o700)
    input = Path.join(unicode, "取引.tsv")
    File.cp!(Path.expand("examples/trades.tsv"), input)
    store = Path.join(unicode, "履歴")
    id = Pnltrace.capture!(input, kernel, store)
    saved = File.read!(Path.join([store, id, "result.json"]))
    assert Pnltrace.replay!(id, kernel, store) == saved
    assert JSON.decode!(saved)["explained_pnl"] == 1460
  end

  @tag :integration
  @tag skip: not match?({:win32, _}, :os.type())
  test "Windows kernel transport treats paths with shell metacharacters literally", %{
    directory: directory
  } do
    literal = Path.join(directory, "literal & (quotes') !%PATH% $ ;")
    File.mkdir!(literal)
    kernel = Path.join(literal, "kernel & (literal).exe")
    File.cp!(kernel!(), kernel)
    input = Path.join(literal, "input & (literal).tsv")
    File.cp!(Path.expand("examples/trades.tsv"), input)
    store = Path.join(literal, "store & (literal)")
    id = Pnltrace.capture!(input, kernel, store)
    snapshot = Path.join(store, id)
    saved = File.read!(Path.join(snapshot, "result.json"))
    assert Pnltrace.replay!(id, kernel, store) == saved
    assert JSON.decode!(saved)["explained_pnl"] == 1460
    assert Enum.sort(File.ls!(snapshot)) == ["input.tsv", "metadata.json", "result.json"]
  end

  @tag :integration
  test "capture never repairs or overwrites a damaged existing snapshot", %{directory: store} do
    kernel = kernel!()
    input = Path.expand("examples/trades.tsv")
    id = Pnltrace.capture!(input, kernel, store)
    snapshot = Path.join(store, id)
    result_path = Path.join(snapshot, "result.json")
    File.write!(result_path, "damaged")

    assert_raise ArgumentError, ~r/checksum/, fn -> Pnltrace.capture!(input, kernel, store) end
    assert File.read!(result_path) == "damaged"
    assert File.ls!(store) == [id]

    File.rm_rf!(snapshot)
    File.mkdir!(snapshot)
    assert_raise File.Error, fn -> Pnltrace.capture!(input, kernel, store) end
    assert File.ls!(snapshot) == []
    assert File.ls!(store) == [id]

    File.rmdir!(snapshot)
    File.write!(snapshot, "existing file")

    assert_raise ArgumentError, ~r/snapshot path/, fn ->
      Pnltrace.capture!(input, kernel, store)
    end

    assert File.read!(snapshot) == "existing file"
  end

  @tag :integration
  test "replay validates all required metadata, hashes, identities and versions", %{
    directory: store
  } do
    kernel = kernel!()
    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), kernel, store)
    metadata_path = Path.join([store, id, "metadata.json"])
    original = metadata_path |> File.read!() |> JSON.decode!()

    mutations = [
      Map.delete(original, "created_at"),
      Map.put(original, "created_at", "not a timestamp"),
      Map.put(original, "created_at", "2026-01-01T00:00:00+01:00"),
      Map.put(original, "created_at", 1),
      Map.put(original, "snapshot_version", 2),
      Map.put(original, "snapshot_version", "1"),
      Map.put(original, "calculation_version", "2"),
      Map.put(original, "calculation_version", 1),
      Map.put(original, "snapshot_id", String.duplicate("0", 64)),
      Map.put(original, "input_sha256", String.duplicate("0", 64)),
      Map.put(original, "result_sha256", String.duplicate("0", 64)),
      Map.put(original, "kernel_sha256", String.duplicate("0", 64)),
      Map.put(original, "input_sha256", nil),
      Map.put(original, "result_sha256", String.duplicate("A", 64))
    ]

    for metadata <- mutations do
      File.write!(metadata_path, JSON.encode(metadata))
      assert_raise ArgumentError, fn -> Pnltrace.replay!(id, kernel, store) end
    end

    File.write!(metadata_path, JSON.encode(original))
    other_id = String.duplicate("0", 64)
    File.rename!(Path.join(store, id), Path.join(store, other_id))

    assert_raise ArgumentError, ~r/identity/, fn ->
      Pnltrace.replay!(other_id, kernel, store)
    end
  end

  @tag :integration
  @tag skip: match?({:win32, _}, :os.type())
  test "snapshot symlinks are rejected instead of following substituted paths", %{
    directory: directory
  } do
    kernel = kernel!()
    store = Path.join(directory, "store")
    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), kernel, store)
    snapshot = Path.join(store, id)
    result_path = Path.join(snapshot, "result.json")
    outside = Path.join(directory, "result.json")
    File.rename!(result_path, outside)
    File.ln_s!(outside, result_path)

    assert_raise ArgumentError, ~r/snapshot path/, fn -> Pnltrace.replay!(id, kernel, store) end

    assert_raise ArgumentError, ~r/snapshot path/, fn ->
      Pnltrace.capture!(Path.expand("examples/trades.tsv"), kernel, store)
    end

    File.rm!(result_path)
    File.rename!(outside, result_path)
    outside_snapshot = Path.join(directory, "snapshot")
    File.rename!(snapshot, outside_snapshot)
    File.ln_s!(outside_snapshot, snapshot)
    assert_raise ArgumentError, ~r/snapshot path/, fn -> Pnltrace.replay!(id, kernel, store) end
  end

  @tag :integration
  @tag skip: match?({:win32, _}, :os.type())
  test "capture detects input or executable changes during calculation and cleans staging", %{
    directory: directory
  } do
    kernel = kernel!()
    store = Path.join(directory, "store")

    for {name, suffix, message} <- [
          {"input", "printf 'changed' > \"$1\"\n", ~r/input changed/},
          {"kernel", "printf '\\n# changed\\n' >> \"$0\"\n", ~r/kernel changed/}
        ] do
      wrapper = shell_kernel!(directory, name, shell_quote(kernel) <> " \"$1\"\n" <> suffix)

      assert_raise ArgumentError, message, fn ->
        Pnltrace.capture!(Path.expand("examples/trades.tsv"), wrapper, store)
      end

      assert File.ls!(store) == []
    end
  end

  @tag :integration
  @tag skip: match?({:win32, _}, :os.type())
  test "replay rejects valid but byte-different output and protects saved input", %{
    directory: directory
  } do
    kernel = kernel!()
    store = Path.join(directory, "store")
    mode = Path.join(directory, "mode")
    File.write!(mode, "capture")

    wrapper =
      shell_kernel!(directory, "controlled-kernel", """
      #{shell_quote(kernel)} "$1"
      case "$(cat #{shell_quote(mode)})" in
        different) printf '\\n' ;;
        mutate) printf 'changed' > "$1" ;;
      esac
      """)

    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), wrapper, store)
    saved_input = File.read!(Path.join([store, id, "input.tsv"]))
    File.write!(mode, "different")
    assert_raise ArgumentError, ~r/replay differs/, fn -> Pnltrace.replay!(id, wrapper, store) end
    File.write!(mode, "mutate")
    assert_raise ArgumentError, ~r/input changed/, fn -> Pnltrace.replay!(id, wrapper, store) end
    assert File.read!(Path.join([store, id, "input.tsv"])) == saved_input
    assert File.ls!(store) == [id]
  end

  @tag :integration
  @tag skip: :os.type() != {:unix, :linux}
  test "replay restricts temporary access while capture preserves store sharing", %{
    directory: directory
  } do
    kernel = kernel!()
    store = Path.join(directory, "private-store")
    File.mkdir!(store)
    File.chmod!(store, 0o700)
    control = Path.join(store, "inherited-mode")
    File.mkdir!(control)
    capture_mode = Bitwise.band(File.stat!(control).mode, 0o777)
    File.rmdir!(control)
    modes = Path.join(directory, "staging-modes")
    inputs = Path.join(directory, "staging-inputs")

    wrapper =
      shell_kernel!(directory, "permission-kernel", """
      stat -c '%a' "$(dirname "$1")" >> #{shell_quote(modes)}
      printf '%s\\n' "$1" >> #{shell_quote(inputs)}
      exec #{shell_quote(kernel)} "$1"
      """)

    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), wrapper, store)
    saved = File.read!(Path.join([store, id, "result.json"]))
    assert Pnltrace.replay!(id, wrapper, store) == saved
    assert File.read!(modes) |> String.split() == [Integer.to_string(capture_mode, 8), "700"]
    assert Bitwise.band(File.stat!(Path.join(store, id)).mode, 0o777) == capture_mode
    [capture_input, replay_input] = File.read!(inputs) |> String.split("\n", trim: true)
    refute File.exists?(Path.dirname(capture_input))
    refute File.exists?(Path.dirname(replay_input))
  end

  @tag :integration
  @tag skip: match?({:win32, _}, :os.type())
  test "CLI surfaces filesystem and kernel failures without publishing", %{directory: directory} do
    store = Path.join(directory, "store")
    input = Path.expand("examples/trades.tsv")
    failed = shell_kernel!(directory, "failed-kernel", "exit 7\n")
    invalid = shell_kernel!(directory, "invalid-kernel", "printf '{}\\n'\n")

    for kernel <- [failed, invalid, Path.join(directory, "missing-kernel")] do
      assert {:error, message} =
               Pnltrace.CLI.run([
                 "capture",
                 "--input",
                 input,
                 "--kernel",
                 kernel,
                 "--store",
                 store
               ])

      assert is_binary(message) and byte_size(message) > 0
      assert not File.exists?(store) or File.ls!(store) == []
    end

    assert {:error, _} =
             Pnltrace.CLI.run([
               "capture",
               "--input",
               Path.join(directory, "missing-input"),
               "--kernel",
               kernel!(),
               "--store",
               store
             ])

    assert {:error, _} =
             Pnltrace.CLI.run(["replay", "../escape", "--kernel", kernel!(), "--store", store])
  end

  defp kernel!, do: System.get_env("PNLTRACE_KERNEL") || raise("set PNLTRACE_KERNEL")

  defp shell_kernel!(directory, name, body) do
    path = Path.join(directory, name)
    File.write!(path, "#!/bin/sh\n" <> String.replace(body, "\r\n", "\n"))
    File.chmod!(path, 0o700)
    path
  end

  defp shell_quote(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"
end
