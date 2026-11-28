defmodule Pnltrace.Kernel do
  @moduledoc false
  @default_timeout 30_000
  @maximum_timeout 2_147_483_647

  @external_resource Path.join(__DIR__, "windows_kernel.ps1")
  @windows_script File.read!(@external_resource)
  @windows_command @windows_script
                   |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
                   |> Base.encode64()

  def default_timeout, do: @default_timeout

  def run!(kernel, input, timeout_ms \\ @default_timeout) do
    unless is_integer(timeout_ms) and timeout_ms in 1..@maximum_timeout,
      do: raise(ArgumentError, "kernel timeout must be between 1 and #{@maximum_timeout} ms")

    kernel = Pnltrace.Paths.expand!(kernel)
    input = Pnltrace.Paths.expand!(input)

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

        if status != 0,
          do: System.cmd(kill, ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)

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
    # OTP can drop pending Windows pipe reads at child exit. The bridge gives the
    # kernel a raw file handle and owns its entire process tree in a native job.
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

    env = [
      # Windows ports accept byte-valued environment strings. ASCII envelopes
      # preserve UTF-8 paths, including code points outside the active code page.
      {"PNLTRACE_KERNEL_PATH_BASE64", Base.encode64(kernel)},
      {"PNLTRACE_KERNEL_INPUT_BASE64", Base.encode64(input)},
      {"PNLTRACE_KERNEL_STDOUT_BASE64", Base.encode64(spool)},
      {"PNLTRACE_KERNEL_TIMEOUT", Integer.to_string(timeout_ms)}
    ]

    port =
      Port.open({:spawn_executable, String.to_charlist(powershell)}, [
        :binary,
        :exit_status,
        :use_stdio,
        :hide,
        args:
          Enum.map(
            ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", @windows_command],
            &String.to_charlist/1
          ),
        env:
          Enum.map(env, fn {key, value} ->
            {String.to_charlist(key), String.to_charlist(value)}
          end)
      ])

    try do
      # Compilation happens before the execution deadline, with its own finite
      # startup budget. The handshake prevents a late bridge from launching work.
      deadline = System.monotonic_time(:millisecond) + 15_000
      status = await_windows_ready(port, "", deadline, timeout_ms)
      if File.exists?(spool <> ".timeout"), do: timed_out!(timeout_ms)
      {if(status == 0, do: File.read!(spool), else: ""), status}
    after
      # Closing stdin cancels the native supervisor; closing a Windows port alone
      # is not guaranteed to terminate the associated operating-system process.
      if Port.info(port), do: Port.close(port)
      Enum.each([spool, spool <> ".timeout"], &remove_output!/1)
    end
  end

  defp await_windows_ready(port, pending, deadline, timeout_ms) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        pending = windows_protocol_tail(pending, data)

        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            timed_out!(timeout_ms)

          String.contains?(pending, "pnltrace-ready") ->
            Port.command(port, "start\n")
            deadline = System.monotonic_time(:millisecond) + timeout_ms + 2_000
            await_windows_exit(port, deadline, timeout_ms)

          true ->
            await_windows_ready(port, pending, deadline, timeout_ms)
        end

      {^port, {:exit_status, status}} ->
        status
    after
      remaining -> timed_out!(timeout_ms)
    end
  end

  defp await_windows_exit(port, deadline, timeout_ms) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, _data}} ->
        if System.monotonic_time(:millisecond) >= deadline, do: timed_out!(timeout_ms)
        await_windows_exit(port, deadline, timeout_ms)

      {^port, {:exit_status, status}} ->
        status
    after
      remaining -> timed_out!(timeout_ms)
    end
  end

  defp windows_protocol_tail(pending, data) do
    combined = pending <> data
    binary_part(combined, max(0, byte_size(combined) - 128), min(128, byte_size(combined)))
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
