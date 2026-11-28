defmodule Pnltrace.Kernel do
  @moduledoc false
  @default_timeout 30_000
  @maximum_timeout 2_147_483_647

  @windows_script """
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  $process = $null
  $output = $null
  $copy = $null
  $status = 1
  try {
    $output = [System.IO.File]::Open(
      $env:PNLTRACE_KERNEL_STDOUT,
      [System.IO.FileMode]::CreateNew,
      [System.IO.FileAccess]::Write,
      [System.IO.FileShare]::None)
    $info = [System.Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $env:PNLTRACE_KERNEL_PATH
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $false
    $info.Arguments = '"' + $env:PNLTRACE_KERNEL_INPUT + '"'
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (-not $process.Start()) { throw 'Could not start kernel' }
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $copy = $process.StandardOutput.BaseStream.CopyToAsync($output)
    $timeout = [int]$env:PNLTRACE_KERNEL_TIMEOUT
    if (-not $process.WaitForExit($timeout)) {
      [System.IO.File]::WriteAllText($env:PNLTRACE_KERNEL_TIMEOUT_FILE, 'timeout')
      $killer = [System.Diagnostics.ProcessStartInfo]::new()
      $killer.FileName = $env:SystemRoot + '\\System32\\taskkill.exe'
      $killer.UseShellExecute = $false
      $killer.CreateNoWindow = $true
      $killer.RedirectStandardOutput = $true
      $killer.RedirectStandardError = $true
      $killer.Arguments = '/PID ' + $process.Id + ' /T /F'
      $killProcess = [System.Diagnostics.Process]::Start($killer)
      try { $killProcess.WaitForExit() } finally { $killProcess.Dispose() }
      if (-not $process.HasExited) { $process.Kill() }
      $process.WaitForExit()
      $copy.GetAwaiter().GetResult()
      exit 124
    }
    $remaining = [Math]::Max(0, $timeout - [int]$timer.ElapsedMilliseconds)
    if (-not $copy.Wait($remaining)) {
      [System.IO.File]::WriteAllText($env:PNLTRACE_KERNEL_TIMEOUT_FILE, 'timeout')
      $process.StandardOutput.Close()
      exit 124
    }
    $copy.GetAwaiter().GetResult()
    $status = $process.ExitCode
  } catch {
    [Console]::Error.WriteLine('pnltrace kernel transport: ' + $_.Exception.Message)
  } finally {
    if ($null -ne $output) { $output.Dispose() }
    if ($null -ne $process) { $process.Dispose() }
  }
  exit $status
  """
  @windows_command @windows_script
                   |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
                   |> Base.encode64()

  def default_timeout, do: @default_timeout

  def run!(kernel, input, timeout_ms \\ @default_timeout) do
    unless is_integer(timeout_ms) and timeout_ms in 1..@maximum_timeout,
      do: raise(ArgumentError, "kernel timeout must be between 1 and #{@maximum_timeout} ms")

    kernel = Path.expand(kernel)
    input = Path.expand(input)

    {output, status} =
      case :os.type() do
        {:win32, _} -> windows_output(kernel, input, timeout_ms)
        _ -> unix_output(kernel, input, timeout_ms)
      end

    unless status == 0, do: raise(ArgumentError, "kernel exited with status #{status}")
    output
  end

  defp unix_output(kernel, input, timeout_ms) do
    port =
      Port.open({:spawn_executable, String.to_charlist(kernel)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args: [String.to_charlist(input)]
      ])

    try do
      deadline = System.monotonic_time(:millisecond) + timeout_ms
      collect_output(port, [], deadline, timeout_ms)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp collect_output(port, chunks, deadline, timeout_ms) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        if System.monotonic_time(:millisecond) >= deadline do
          stop_unix_kernel(port)
          timed_out!(timeout_ms)
        end

        collect_output(port, [data | chunks], deadline, timeout_ms)

      {^port, {:exit_status, status}} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
    after
      remaining ->
        stop_unix_kernel(port)
        timed_out!(timeout_ms)
    end
  end

  defp stop_unix_kernel(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        # OTP gives each Unix port child its own process group. Kill the group
        # so wrappers cannot leave a worker holding the output pipe open.
        kill = System.find_executable("kill") || "/bin/kill"
        {_, status} = System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
        if status != 0, do: System.cmd(kill, ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)

        await_exit(port)

      nil ->
        :ok
    end
  end

  defp await_exit(port) do
    receive do
      {^port, {:data, _}} -> await_exit(port)
      {^port, {:exit_status, _}} -> :ok
    after
      5_000 -> :ok
    end
  end

  defp timed_out!(timeout_ms),
    do: raise(ArgumentError, "kernel timed out after #{timeout_ms} ms")

  defp windows_output(kernel, input, timeout_ms) do
    # OTP's Windows port can drop pending stdout reads when the child exits. This
    # fixed bridge drains raw bytes before exiting; its own stdout is unused.
    spool =
      Path.join(
        Path.dirname(input),
        ".kernel-stdout-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      )

    timeout_file = spool <> ".timeout"

    powershell =
      Path.join([
        System.fetch_env!("SystemRoot"),
        "System32",
        "WindowsPowerShell",
        "v1.0",
        "powershell.exe"
      ])

    try do
      {_, status} =
        System.cmd(
          powershell,
          ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", @windows_command],
          env: [
            {"PNLTRACE_KERNEL_PATH", kernel},
            {"PNLTRACE_KERNEL_INPUT", input},
            {"PNLTRACE_KERNEL_STDOUT", spool},
            {"PNLTRACE_KERNEL_TIMEOUT", Integer.to_string(timeout_ms)},
            {"PNLTRACE_KERNEL_TIMEOUT_FILE", timeout_file}
          ]
        )

      if File.exists?(timeout_file), do: timed_out!(timeout_ms)
      {if(status == 0, do: File.read!(spool), else: ""), status}
    after
      Enum.each([spool, timeout_file], &remove_output!/1)
    end
  end

  defp remove_output!(path) do
      case File.rm(path) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          raise File.Error, reason: reason, action: "remove kernel output", path: path
      end
  end
end
