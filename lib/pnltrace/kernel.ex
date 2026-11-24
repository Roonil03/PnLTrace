defmodule Pnltrace.Kernel do
  @moduledoc false

  @windows_script """
  $ErrorActionPreference = 'Stop'
  $ProgressPreference = 'SilentlyContinue'
  $process = $null
  $output = $null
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
    $process.StandardOutput.BaseStream.CopyTo($output)
    $process.WaitForExit()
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

  def run!(kernel, input) do
    kernel = Path.expand(kernel)
    input = Path.expand(input)

    {output, status} =
      case :os.type() do
        {:win32, _} -> windows_output(kernel, input)
        _ -> System.cmd(kernel, [input])
      end

    unless status == 0, do: raise(ArgumentError, "kernel exited with status #{status}")
    output
  end

  defp windows_output(kernel, input) do
    # OTP's Windows port can drop pending stdout reads when the child exits. This
    # fixed bridge drains raw bytes before exiting; its own stdout is unused.
    spool =
      Path.join(
        Path.dirname(input),
        ".kernel-stdout-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      )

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
            {"PNLTRACE_KERNEL_STDOUT", spool}
          ]
        )

      {if(status == 0, do: File.read!(spool), else: ""), status}
    after
      case File.rm(spool) do
        :ok ->
          :ok

        {:error, :enoent} ->
          :ok

        {:error, reason} ->
          raise File.Error, reason: reason, action: "remove kernel output", path: spool
      end
    end
  end
end
