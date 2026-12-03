defmodule Pnltrace.KernelTest do
  use ExUnit.Case, async: false
  alias Pnltrace.Kernel

  @fixture_timeout if(match?({:win32, _}, :os.type()), do: 2_000, else: 250)
  @elapsed_limit if(match?({:win32, _}, :os.type()), do: 20_000, else: 5_000)

  setup_all do
    directory = temporary_directory!()
    on_exit(fn -> File.rm_rf!(directory) end)
    %{kernel: fixture_kernel!(directory)}
  end

  setup do
    directory = temporary_directory!()
    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory, input: Path.join(directory, "input & (literal).tsv")}
  end

  test "validates the configured timeout before launching a process" do
    assert Kernel.default_timeout() == 30_000

    for timeout <- [0, -1, 2_147_483_648, :infinity, "1000", 1.5] do
      assert_raise ArgumentError, ~r/kernel timeout must be between/, fn ->
        Kernel.run!("missing executable", "missing input", timeout)
      end
    end
  end

  test "validates the output budget before launching a process" do
    assert Kernel.default_max_output_bytes() == 16_777_216

    for maximum <- [0, -1, 2_147_483_648, :infinity, "32", 1.5] do
      assert_raise ArgumentError, ~r/kernel output limit must be between/, fn ->
        Kernel.run!("missing executable", "missing input", 1000, maximum)
      end
    end
  end

  test "preserves bytes below and at the budget and rejects one byte over", context do
    for count <- [31, 32] do
      File.write!(context.input, "bytes#{count}")
      expected = binary_part(:binary.copy(<<0, 255, 65, 10>>, 8), 0, count)
      assert Kernel.run!(context.kernel, context.input, 5_000, 32) == expected
    end

    File.write!(context.input, "bytes33")

    assert_raise ArgumentError, "kernel stdout exceeded 32 bytes", fn ->
      Kernel.run!(context.kernel, context.input, 5_000, 32)
    end

    assert File.ls!(context.directory) == [Path.basename(context.input)]
  end

  test "overflow stops a live producer", context do
    File.write!(context.input, "noisy")

    assert_raise ArgumentError, "kernel stdout exceeded 16 bytes", fn ->
      Kernel.run!(context.kernel, context.input, 5_000, 16)
    end

    pid = (context.input <> ".pid") |> File.read!() |> String.trim() |> String.to_integer()
    refute process_alive?(pid)
  end

  test "drains complete binary stdout and preserves ordinary exit statuses", %{
    kernel: kernel,
    input: input,
    directory: directory
  } do
    File.write!(input, "output")
    assert Kernel.run!(kernel, input, 5_000) == :binary.copy(<<0, 255, 65, 10>>, 65_536)
    assert File.ls!(directory) == [Path.basename(input)]

    for status <- [7, 124] do
      File.write!(input, "exit#{status}")

      assert_raise ArgumentError, "kernel exited with status #{status}", fn ->
        Kernel.run!(kernel, input, 5_000)
      end
    end

    assert File.ls!(directory) == [Path.basename(input)]
  end

  test "terminates a hung executable and removes transport files", %{
    kernel: kernel,
    input: input,
    directory: directory
  } do
    File.write!(input, "hang")
    started = System.monotonic_time(:millisecond)

    assert_raise ArgumentError, "kernel timed out after #{@fixture_timeout} ms", fn ->
      Kernel.run!(kernel, input, @fixture_timeout)
    end

    assert System.monotonic_time(:millisecond) - started < @elapsed_limit
    pid = File.read!(input <> ".pid") |> String.trim() |> String.to_integer()
    refute process_alive?(pid)

    assert Enum.sort(File.ls!(directory)) ==
             Enum.sort([Path.basename(input), Path.basename(input) <> ".pid"])
  end

  test "stdout activity cannot extend the execution deadline", %{
    kernel: kernel,
    input: input,
    directory: directory
  } do
    File.write!(input, "noisy")

    assert_raise ArgumentError, "kernel timed out after #{@fixture_timeout} ms", fn ->
      Kernel.run!(kernel, input, @fixture_timeout)
    end

    pid = File.read!(input <> ".pid") |> String.trim() |> String.to_integer()
    refute process_alive?(pid)
    refute Enum.any?(File.ls!(directory), &String.starts_with?(&1, ".kernel-stdout-"))
  end

  test "capture and replay remove staging directories after a timeout or overflow", %{
    kernel: fixture,
    input: input,
    directory: directory
  } do
    kernel = Path.join(directory, Path.basename(fixture))
    File.cp!(fixture, kernel)
    if match?({:unix, _}, :os.type()), do: File.chmod!(kernel, 0o700)

    for {mode, timeout, maximum, message} <- [
          {"hang", @fixture_timeout, Kernel.default_max_output_bytes(),
           "kernel timed out after #{@fixture_timeout} ms"},
          {"output", 5_000, 32, "kernel stdout exceeded 32 bytes"}
        ] do
      store = Path.join(directory, "snapshots-" <> mode)
      File.write!(input, "V\t1\t0\n")
      File.write!(kernel <> ".mode", mode)

      assert_raise ArgumentError, message, fn ->
        Pnltrace.capture!(input, kernel, store, timeout, maximum)
      end

      assert File.ls!(store) == []
      capture_stage = File.read!(kernel <> ".input") |> Path.dirname()
      refute File.exists?(capture_stage)

      result =
        %{
          "calculation_version" => "1",
          "recorded_pnl" => 0,
          "explained_pnl" => 0,
          "residual" => 0,
          "positions" => [],
          "signals" => [],
          "fills" => [],
          "components" =>
            Map.new(
              ~w(position_pnl signal_pnl execution_pnl fees net_execution_pnl explained_pnl),
              &{&1, 0}
            )
        }
        |> Pnltrace.JSON.encode()

      File.write!(kernel <> ".result", result)
      File.write!(kernel <> ".mode", "snapshot")
      id = Pnltrace.capture!(input, kernel, store, 5_000)
      snapshot = Path.join(store, id)
      saved = Map.new(File.ls!(snapshot), &{&1, File.read!(Path.join(snapshot, &1))})
      File.write!(kernel <> ".mode", mode)

      # A replay budget must first admit the saved result, then constrain the
      # replacement producer. Archive limits are tested separately.
      replay_maximum = if mode == "output", do: byte_size(result), else: maximum

      replay_message =
        if mode == "output", do: "kernel stdout exceeded #{replay_maximum} bytes", else: message

      assert_raise ArgumentError, replay_message, fn ->
        Pnltrace.replay!(id, kernel, store, timeout, replay_maximum)
      end

      assert File.ls!(store) == [id]
      assert Map.new(File.ls!(snapshot), &{&1, File.read!(Path.join(snapshot, &1))}) == saved
      replay_stage = File.read!(kernel <> ".input") |> Path.dirname()
      refute File.exists?(replay_stage)
    end
  end

  defp temporary_directory! do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-kernel-test-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    directory
  end

  defp fixture_kernel!(directory) do
    if match?({:win32, _}, :os.type()) do
      path = Path.join(directory, "fixture & (kernel).exe")

      source = """
      using System;
      using System.IO;
      using System.Diagnostics;
      using System.Threading;
      public class KernelFixture {
        public static int Main(string[] args) {
          string mode = File.ReadAllText(args[0]);
          string executable = System.Reflection.Assembly.GetExecutingAssembly().Location;
          if (File.Exists(executable + ".mode")) {
            mode = File.ReadAllText(executable + ".mode");
            File.WriteAllText(executable + ".input", args[0]);
          }
          if (mode.StartsWith("exit")) return Int32.Parse(mode.Substring(4));
          Stream output = Console.OpenStandardOutput();
          if (mode == "snapshot") {
            byte[] result = File.ReadAllBytes(executable + ".result");
            output.Write(result, 0, result.Length);
            return 0;
          }
          byte[] bytes = new byte[] {0, 255, 65, 10};
          if (mode.StartsWith("bytes")) {
            int count = Int32.Parse(mode.Substring(5));
            for (int i = 0; i < count; i++) output.WriteByte(bytes[i % 4]);
            return 0;
          }
          if (mode == "output") {
            byte[] buffer = new byte[262144];
            for (int i = 0; i < buffer.Length; i++) buffer[i] = bytes[i % 4];
            output.Write(buffer, 0, buffer.Length);
            return 0;
          }
          File.WriteAllText(args[0] + ".pid", Process.GetCurrentProcess().Id.ToString());
          while (true) {
            if (mode == "noisy") output.Write(bytes, 0, bytes.Length);
            Thread.Sleep(1);
          }
        }
      }
      """

      {output, status} =
        powershell(
          "Add-Type -TypeDefinition $env:PNLTRACE_TEST_SOURCE -OutputAssembly $env:PNLTRACE_TEST_EXE -OutputType ConsoleApplication",
          env: [{"PNLTRACE_TEST_SOURCE", source}, {"PNLTRACE_TEST_EXE", path}]
        )

      assert status == 0, output
      path
    else
      path = Path.join(directory, "fixture & (kernel)")

      File.write!(
        path,
        """
        #!/bin/sh
        mode=$(cat "$1")
        if [ -f "$0.mode" ]; then
          mode=$(cat "$0.mode")
          printf '%s' "$1" > "$0.input"
        fi
        case "$mode" in
          exit7) exit 7 ;;
          exit124) exit 124 ;;
          snapshot) cat "$0.result"; exit 0 ;;
          bytes*)
            n=${mode#bytes}; i=0
            while [ "$i" -lt "$n" ]; do printf '\\000\\377A\\n'; i=$((i + 4)); done | head -c "$n"
            exit 0 ;;
          output)
            i=0
            while [ "$i" -lt 65536 ]; do printf '\\000\\377A\\n'; i=$((i + 1)); done
            exit 0 ;;
          noisy)
            printf '%s' "$$" > "$1.pid"
            while :; do printf 'partial output\\n'; done ;;
          hang)
            printf '%s' "$$" > "$1.pid"
            sleep 30 ;;
        esac
        """
        |> String.replace("\r\n", "\n")
      )

      File.chmod!(path, 0o700)
      path
    end
  end

  defp process_alive?(pid) do
    if match?({:win32, _}, :os.type()) do
      {_, status} =
        powershell(
          "try { [void][System.Diagnostics.Process]::GetProcessById(#{pid}); exit 0 } catch { exit 1 }"
        )

      status == 0
    else
      {_, status} =
        System.cmd(System.find_executable("kill"), ["-0", Integer.to_string(pid)],
          stderr_to_stdout: true
        )

      status == 0
    end
  end

  defp powershell(script, options \\ []) do
    executable =
      Path.join([
        System.fetch_env!("SystemRoot"),
        "System32",
        "WindowsPowerShell",
        "v1.0",
        "powershell.exe"
      ])

    encoded = script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()

    System.cmd(
      executable,
      ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
      options
    )
  end
end
