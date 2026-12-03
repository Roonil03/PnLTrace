defmodule Pnltrace.Kernel do
  @moduledoc false
  @default_timeout 30_000
  @maximum_timeout 2_147_483_647
  @default_max_output_bytes 16_777_216
  @maximum_output_bytes 2_147_483_647

  @external_resource Path.join(__DIR__, "windows_kernel.ps1")
  @windows_script File.read!(@external_resource)
  @windows_command @windows_script
                   |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
                   |> Base.encode64()

  def default_timeout, do: @default_timeout
  def default_max_output_bytes, do: @default_max_output_bytes

  def run!(
        kernel,
        input,
        timeout_ms \\ @default_timeout,
        max_output_bytes \\ @default_max_output_bytes
      ) do
    unless is_integer(timeout_ms) and timeout_ms in 1..@maximum_timeout,
      do: raise(ArgumentError, "kernel timeout must be between 1 and #{@maximum_timeout} ms")

    unless is_integer(max_output_bytes) and max_output_bytes in 1..@maximum_output_bytes,
      do:
        raise(
          ArgumentError,
          "kernel output limit must be between 1 and #{@maximum_output_bytes} bytes"
        )

    kernel = Pnltrace.Paths.expand!(kernel)
    input = Pnltrace.Paths.expand!(input)

    {output, status} =
      case :os.type() do
        {:win32, _} -> windows_output(kernel, input, timeout_ms, max_output_bytes)
        _ -> unix_output(kernel, input, timeout_ms, max_output_bytes)
      end

    unless status == 0, do: raise(ArgumentError, "kernel exited with status #{status}")
    output
  end

  defp unix_output(kernel, input, timeout_ms, max_output_bytes) do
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
      collect_output(port, [], 0, deadline, timeout_ms, max_output_bytes)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp collect_output(port, chunks, size, deadline, timeout_ms, max_output_bytes) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        if System.monotonic_time(:millisecond) >= deadline do
          stop_unix_kernel(port)
          timed_out!(timeout_ms)
        end

        size = size + byte_size(data)

        if size > max_output_bytes do
          stop_unix_kernel(port)
          output_limit!(max_output_bytes)
        end

        collect_output(port, [data | chunks], size, deadline, timeout_ms, max_output_bytes)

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

  defp output_limit!(max_output_bytes),
    do: raise(ArgumentError, "kernel stdout exceeded #{max_output_bytes} bytes")

  defp windows_output(kernel, input, timeout_ms, max_output_bytes) do
    # The native bridge captures bounded stdout over an anonymous pipe. Both the
    # result and termination reason travel over the inherited caller pipe; no
    # pathname in the writable capture stage is trusted for transport.
    powershell =
      Path.join([
        System.fetch_env!("SystemRoot"),
        "System32",
        "WindowsPowerShell",
        "v1.0",
        "powershell.exe"
      ])

    env = [
      {"PNLTRACE_KERNEL_PATH_BASE64", Base.encode64(kernel)},
      {"PNLTRACE_KERNEL_INPUT_BASE64", Base.encode64(input)},
      {"PNLTRACE_KERNEL_TIMEOUT", Integer.to_string(timeout_ms)},
      {"PNLTRACE_KERNEL_MAX_OUTPUT_BYTES", Integer.to_string(max_output_bytes)}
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
      deadline = System.monotonic_time(:millisecond) + 15_000
      {"pnltrace-ready", ""} = windows_line(port, "", deadline, timeout_ms)
      Port.command(port, "start\n")
      deadline = System.monotonic_time(:millisecond) + timeout_ms + 15_000
      windows_frames(port, "", [], 0, deadline, timeout_ms, max_output_bytes)
    after
      # EOF on stdin cancels the supervisor and closes its kill-on-close job.
      if Port.info(port), do: Port.close(port)
    end
  end

  defp windows_frames(port, pending, chunks, size, deadline, timeout_ms, max_output_bytes) do
    {line, pending} = windows_line(port, pending, deadline, timeout_ms)

    case line do
      "data:" <> encoded ->
        data = Base.decode64!(encoded)
        size = size + byte_size(data)
        if size > max_output_bytes, do: output_limit!(max_output_bytes)
        Port.command(port, "ack\n")

        windows_frames(
          port,
          pending,
          [data | chunks],
          size,
          deadline,
          timeout_ms,
          max_output_bytes
        )

      "exit:" <> status ->
        Port.command(port, "ack\n")
        await_windows_exit(port, deadline, timeout_ms)
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), String.to_integer(status)}

      "timeout" ->
        Port.command(port, "ack\n")
        await_windows_exit(port, deadline, timeout_ms)
        timed_out!(timeout_ms)

      "limit" ->
        Port.command(port, "ack\n")
        await_windows_exit(port, deadline, timeout_ms)
        output_limit!(max_output_bytes)

      _ ->
        raise ArgumentError, "invalid kernel transport response"
    end
  end

  defp windows_line(port, pending, deadline, timeout_ms) do
    case :binary.match(pending, "\n") do
      {index, 1} ->
        <<line::binary-size(index), "\n", rest::binary>> = pending
        {String.trim_trailing(line, "\r"), rest}

      :nomatch ->
        if byte_size(pending) > 65_550,
          do: raise(ArgumentError, "kernel transport frame too large")

        remaining = max(0, deadline - System.monotonic_time(:millisecond))

        receive do
          {^port, {:data, data}} ->
            if System.monotonic_time(:millisecond) >= deadline, do: timed_out!(timeout_ms)
            windows_line(port, pending <> data, deadline, timeout_ms)

          {^port, {:exit_status, status}} ->
            raise ArgumentError, "kernel transport exited before result with status #{status}"
        after
          remaining -> timed_out!(timeout_ms)
        end
    end
  end

  defp await_windows_exit(port, deadline, timeout_ms) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        raise ArgumentError, "kernel transport exited with status #{status}"
    after
      remaining -> timed_out!(timeout_ms)
    end
  end
end
