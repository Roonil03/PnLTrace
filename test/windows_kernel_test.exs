defmodule Pnltrace.WindowsKernelTest do
  use ExUnit.Case, async: false
  alias Pnltrace.Kernel

  if not match?({:win32, _}, :os.type()), do: @moduletag(skip: "Windows native supervision")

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

  test "compiler scratch and captured output stay outside inherited shared TEMP", context do
    shared = Path.join(context.directory, "shared temp")
    File.mkdir!(shared)
    previous = Map.new(["TEMP", "TMP"], &{&1, System.get_env(&1)})
    System.put_env(%{"TEMP" => shared, "TMP" => shared})

    try do
      File.write!(context.input, "output")

      assert Kernel.run!(context.kernel, context.input, 5_000) ==
               :binary.copy(<<0, 255, 65, 10>>, 65_536)

      assert File.ls!(shared) == []

      assert_raise ArgumentError, "kernel stdout exceeded 32 bytes", fn ->
        Kernel.run!(context.kernel, context.input, 5_000, 32)
      end

      assert File.ls!(shared) == []
    after
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end
  end

  test "kills an orphan that retains inherited stdout after its parent exits", context do
    File.write!(context.input, "orphan")
    started = System.monotonic_time(:millisecond)

    assert_raise ArgumentError, "kernel timed out after 3000 ms", fn ->
      Kernel.run!(context.kernel, context.input, 3_000)
    end

    assert System.monotonic_time(:millisecond) - started < 20_000
    assert length(fixture_pids(context.input)) == 2
    assert_dead!(fixture_pids(context.input))
    assert_no_transport_files!(context.directory)
  end

  test "bounds shutdown of a noisy process tree", context do
    File.write!(context.input, "tree")
    started = System.monotonic_time(:millisecond)

    assert_raise ArgumentError, "kernel timed out after 10000 ms", fn ->
      Kernel.run!(context.kernel, context.input, 10_000)
    end

    assert System.monotonic_time(:millisecond) - started < 30_000
    assert length(fixture_pids(context.input)) == 7
    assert_dead!(fixture_pids(context.input))
    assert_no_transport_files!(context.directory)
  end

  test "overflow terminates every member of a small process tree", context do
    File.write!(context.input, "tree")

    assert_raise ArgumentError, "kernel stdout exceeded 1024 bytes", fn ->
      Kernel.run!(context.kernel, context.input, 10_000, 1_024)
    end

    assert length(fixture_pids(context.input)) == 7
    assert_dead!(fixture_pids(context.input))
    assert_no_transport_files!(context.directory)
  end

  test "isolates twelve concurrent binary outputs", context do
    1..12
    |> Task.async_stream(
      fn index ->
        input = Path.join(context.directory, "input #{index} & (literal).tsv")
        File.write!(input, "output")
        Kernel.run!(context.kernel, input, 5_000)
      end,
      max_concurrency: 12,
      timeout: 30_000
    )
    |> Enum.each(fn result ->
      assert result == {:ok, :binary.copy(<<0, 255, 65, 10>>, 65_536)}
    end)

    assert_no_transport_files!(context.directory)
  end

  test "an abandoned bridge startup cannot launch a late kernel", context do
    File.write!(context.input, "orphan")
    port = bridge_port(context.kernel, context.input)
    {:os_pid, bridge_pid} = Port.info(port, :os_pid)
    Port.close(port)

    assert_dead!([bridge_pid])
    assert fixture_pids(context.input) == []
    assert_no_transport_files!(context.directory)
  end

  test "closing bridge stdin cancels its active native job", context do
    File.write!(context.input, "orphan")
    port = bridge_port(context.kernel, context.input)
    {:os_pid, bridge_pid} = Port.info(port, :os_pid)
    await_ready!(port, "")
    Port.command(port, "start\n")
    await_file!(context.input <> ".pid.1", System.monotonic_time(:millisecond) + 5_000)
    Port.close(port)

    assert_dead!([bridge_pid | fixture_pids(context.input)])
    assert_no_transport_files!(context.directory)
  end

  defp bridge_port(kernel, input) do
    source = Path.expand("../lib/pnltrace", __DIR__)

    script =
      File.read!(Path.join(source, "windows_compiler.ps1")) <>
        "\n" <>
        File.read!(Path.join(source, "windows_kernel.ps1"))

    encoded = Pnltrace.WindowsScript.command(script)

    Port.open({:spawn_executable, String.to_charlist(powershell_path())}, [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      args:
        Enum.map(
          ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
          &String.to_charlist/1
        ),
      env:
        Enum.map(
          [
            {"PNLTRACE_KERNEL_PATH_BASE64", Base.encode64(kernel)},
            {"PNLTRACE_KERNEL_INPUT_BASE64", Base.encode64(input)},
            {"PNLTRACE_KERNEL_MAX_OUTPUT_BYTES", "16777216"},
            {"PNLTRACE_KERNEL_TIMEOUT", "30000"}
          ],
          fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end
        )
    ])
  end

  defp await_ready!(port, pending) do
    receive do
      {^port, {:data, data}} ->
        pending = pending <> data
        unless String.contains?(pending, "pnltrace-ready"), do: await_ready!(port, pending)

      {^port, {:exit_status, status}} ->
        flunk("bridge exited before ready with status #{status}")
    after
      15_000 -> flunk("bridge did not become ready")
    end
  end

  defp await_file!(path, deadline) do
    unless File.exists?(path) do
      assert System.monotonic_time(:millisecond) < deadline, "fixture did not start"
      Process.sleep(10)
      await_file!(path, deadline)
    end
  end

  defp assert_dead!(pids) do
    ids = Enum.join(pids, ",")

    script = """
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    do {
      $alive = @(#{ids}) | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue }
      if ($alive.Count -eq 0) { exit 0 }
      Start-Sleep -Milliseconds 10
    } while ($deadline.ElapsedMilliseconds -lt 5000)
    [Console]::Error.WriteLine('still running: ' + ($alive -join ', '))
    exit 1
    """

    {output, status} = powershell(script, stderr_to_stdout: true)
    assert status == 0, output
  end

  defp fixture_pids(input) do
    directory = Path.dirname(input)
    prefix = Path.basename(input) <> ".pid."

    # Windows TEMP may contain an 8.3 directory alias. Read that literal directory
    # instead of asking a glob to discover the alias among long-name entries.
    File.ls!(directory)
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.map(fn name ->
      Path.join(directory, name) |> File.read!() |> String.trim() |> String.to_integer()
    end)
  end

  defp assert_no_transport_files!(directory) do
    refute Enum.any?(File.ls!(directory), &String.starts_with?(&1, ".kernel-stdout-"))
  end

  defp temporary_directory! do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-windows-test-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    directory
  end

  defp fixture_kernel!(directory) do
    path = Path.join(directory, "fixture & (kernel).exe")

    source = """
    using System;
    using System.IO;
    using System.Diagnostics;
    using System.Threading;
    public class WindowsKernelFixture {
      public static int Main(string[] args) {
        string input = args[0];
        string mode = args.Length > 1 ? args[1] : File.ReadAllText(input);
        int depth = args.Length > 2 ? Int32.Parse(args[2]) : 0;
        if (mode == "output") {
          byte[] bytes = new byte[262144];
          byte[] pattern = new byte[] {0, 255, 65, 10};
          for (int i = 0; i < bytes.Length; i++) bytes[i] = pattern[i % 4];
          Console.OpenStandardOutput().Write(bytes, 0, bytes.Length);
          return 0;
        }
        File.WriteAllText(input + ".pid." + depth, Process.GetCurrentProcess().Id.ToString());
        if (mode == "orphan" || (mode == "tree" && depth < 6)) {
          ProcessStartInfo child = new ProcessStartInfo(Process.GetCurrentProcess().MainModule.FileName);
          child.Arguments = "\\\"" + input + "\\\" " + (mode == "orphan" ? "worker" : "tree") + " " + (depth + 1);
          child.UseShellExecute = false;
          child.CreateNoWindow = true;
          Process.Start(child);
          while (!File.Exists(input + ".pid." + (depth + 1))) Thread.Sleep(1);
          if (mode == "orphan") return 0;
        }
        byte[] output = new byte[] {0, 255, 65, 10};
        Stream stdout = Console.OpenStandardOutput();
        while (true) { stdout.Write(output, 0, output.Length); Thread.Sleep(1); }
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
  end

  defp powershell(script, options) do
    encoded = script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()

    System.cmd(
      powershell_path(),
      ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
      options
    )
  end

  defp powershell_path do
    Path.join([
      System.fetch_env!("SystemRoot"),
      "System32",
      "WindowsPowerShell",
      "v1.0",
      "powershell.exe"
    ])
  end
end
