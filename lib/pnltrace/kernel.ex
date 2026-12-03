defmodule Pnltrace.Kernel do
  @moduledoc false
  @default_timeout 30_000
  @maximum_timeout 2_147_483_647
  @default_max_output_bytes 16_777_216
  @maximum_output_bytes 2_147_483_647

  if match?({:unix, _}, :os.type()) do
    @unix_helper_path Path.join([
                        Mix.Project.build_path(),
                        "pnltrace_native",
                        "pnltrace-unix-supervisor"
                      ])
    @external_resource @unix_helper_path
    @unix_helper File.read!(@unix_helper_path)
  else
    @unix_helper nil
  end

  @windows_script_path Path.join(__DIR__, "windows_kernel.ps1")
  @windows_compiler_path Path.join(__DIR__, "windows_compiler.ps1")
  @external_resource @windows_script_path
  @external_resource @windows_compiler_path
  @windows_command Pnltrace.WindowsScript.command(
                     File.read!(@windows_compiler_path) <>
                       "\n" <> File.read!(@windows_script_path)
                   )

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
    # Each invocation gets a private, exclusively created directory. The helper
    # bytes come from the compiled application, never from a capture stage.
    directory =
      Path.join(
        Pnltrace.Paths.unix_supervisor_root!(),
        "pnltrace-supervisor-" <> Base.encode16(:crypto.strong_rand_bytes(16))
      )

    # mkdir's mode is applied atomically, even with a permissive caller umask.
    case System.cmd("/bin/mkdir", ["-m", "700", directory], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {message, _} ->
        raise ArgumentError, "could not create private supervisor directory: #{message}"
    end

    try do
      helper = Path.join(directory, "supervisor")
      File.write!(helper, @unix_helper, [:binary, :write, :exclusive])
      File.chmod!(helper, 0o700)

      port =
        Port.open({:spawn_executable, String.to_charlist(helper)}, [
          :binary,
          :exit_status,
          :use_stdio,
          :hide,
          args:
            Enum.map(
              [kernel, input, Integer.to_string(timeout_ms), Integer.to_string(max_output_bytes)],
              &String.to_charlist/1
            )
        ])

      # The running executable stays mapped after unlinking. Remove it before
      # starting kernel work, including when the owning BEAM process is killed.
      supervised_output(port, timeout_ms, max_output_bytes, fn -> File.rm_rf!(directory) end)
    after
      File.rm_rf!(directory)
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

    supervised_output(port, timeout_ms, max_output_bytes)
  end

  defp supervised_output(port, timeout_ms, max_output_bytes, ready \\ fn -> :ok end) do
    try do
      deadline = System.monotonic_time(:millisecond) + 15_000
      {"pnltrace-ready", ""} = transport_line(port, "", deadline, timeout_ms)
      ready.()
      Port.command(port, "start\n")
      deadline = System.monotonic_time(:millisecond) + timeout_ms + 15_000
      transport_frames(port, "", [], 0, deadline, timeout_ms, max_output_bytes)
    after
      # EOF cancels the supervisor's owned process group or kill-on-close job.
      if Port.info(port), do: Port.close(port)
    end
  end

  defp transport_frames(port, pending, chunks, size, deadline, timeout_ms, max_output_bytes) do
    {line, pending} = transport_line(port, pending, deadline, timeout_ms)

    case line do
      "data:" <> encoded ->
        data = Base.decode64!(encoded)
        size = size + byte_size(data)
        if size > max_output_bytes, do: output_limit!(max_output_bytes)
        Port.command(port, "ack\n")

        transport_frames(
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
        await_transport_exit(port, deadline, timeout_ms)
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), String.to_integer(status)}

      "timeout" ->
        Port.command(port, "ack\n")
        await_transport_exit(port, deadline, timeout_ms)
        timed_out!(timeout_ms)

      "limit" ->
        Port.command(port, "ack\n")
        await_transport_exit(port, deadline, timeout_ms)
        output_limit!(max_output_bytes)

      _ ->
        raise ArgumentError, "invalid kernel transport response"
    end
  end

  defp transport_line(port, pending, deadline, timeout_ms) do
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
            transport_line(port, pending <> data, deadline, timeout_ms)

          {^port, {:exit_status, status}} ->
            raise ArgumentError, "kernel transport exited before result with status #{status}"
        after
          remaining -> timed_out!(timeout_ms)
        end
    end
  end

  defp await_transport_exit(port, deadline, timeout_ms) do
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
