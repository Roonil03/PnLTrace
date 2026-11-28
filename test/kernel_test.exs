defmodule Pnltrace.KernelTest do
  use ExUnit.Case, async: true
  alias Pnltrace.Kernel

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

    assert_raise ArgumentError, "kernel timed out after 250 ms", fn ->
      Kernel.run!(kernel, input, 250)
    end

    assert System.monotonic_time(:millisecond) - started < 5_000
    pid = File.read!(input <> ".pid") |> String.trim() |> String.to_integer()
    refute process_alive?(pid)
    assert Enum.sort(File.ls!(directory)) == Enum.sort([Path.basename(input), Path.basename(input) <> ".pid"])
  end

  test "stdout activity cannot extend the execution deadline", %{
    kernel: kernel,
    input: input,
    directory: directory
  } do
    File.write!(input, "noisy")

    assert_raise ArgumentError, "kernel timed out after 250 ms", fn ->
      Kernel.run!(kernel, input, 250)
    end

    pid = File.read!(input <> ".pid") |> String.trim() |> String.to_integer()
    refute process_alive?(pid)
    refute Enum.any?(File.ls!(directory), &String.starts_with?(&1, ".kernel-stdout-"))
  end

  defp temporary_directory! do
    directory = Path.join(System.tmp_dir!(), "pnltrace-kernel-test-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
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
          if (mode.StartsWith("exit")) return Int32.Parse(mode.Substring(4));
          Stream output = Console.OpenStandardOutput();
          byte[] bytes = new byte[] {0, 255, 65, 10};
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
        powershell("Add-Type -TypeDefinition $env:PNLTRACE_TEST_SOURCE -OutputAssembly $env:PNLTRACE_TEST_EXE -OutputType ConsoleApplication",
          env: [{"PNLTRACE_TEST_SOURCE", source}, {"PNLTRACE_TEST_EXE", path}]
        )

      assert status == 0, output
      path
    else
      path = Path.join(directory, "fixture & (kernel)")

      File.write!(path, """
      #!/bin/sh
      case "$(cat "$1")" in
        exit7) exit 7 ;;
        exit124) exit 124 ;;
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
      """ |> String.replace("\r\n", "\n"))

      File.chmod!(path, 0o700)
      path
    end
  end

  defp process_alive?(pid) do
    if match?({:win32, _}, :os.type()) do
      {_, status} = powershell("try { [void][System.Diagnostics.Process]::GetProcessById(#{pid}); exit 0 } catch { exit 1 }")
      status == 0
    else
      {_, status} = System.cmd(System.find_executable("kill"), ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
      status == 0
    end
  end

  defp powershell(script, options \\ []) do
    executable = Path.join([System.fetch_env!("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"])
    encoded = script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()
    System.cmd(executable, ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded], options)
  end
end
