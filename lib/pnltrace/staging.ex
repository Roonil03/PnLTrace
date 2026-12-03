defmodule Pnltrace.Staging do
  @moduledoc false
  import Bitwise

  @staging_script Path.join(__DIR__, "windows_staging.ps1")
  @compiler_script Path.join(__DIR__, "windows_compiler.ps1")
  @external_resource @staging_script
  @external_resource @compiler_script
  @windows_command (File.read!(@compiler_script) <> "\n" <> File.read!(@staging_script))
                   |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
                   |> Base.encode64()

  # The callback and cleanup both run while the parent remains protected. Same-user
  # processes and the caller-selected executable are part of the trust boundary.
  def with_directory!(parent, prefix, private?, callback) do
    parent = Pnltrace.Paths.expand!(parent)

    case :os.type() do
      {:win32, _} -> windows_directory!(parent, prefix, private?, callback)
      {:unix, _} -> unix_directory!(parent, prefix, private?, callback)
      _ -> raise ArgumentError, "protected staging is unsupported on this platform"
    end
  end

  def replay_root! do
    case :os.type() do
      {:win32, _} ->
        # TEMP can be shared. LocalAppData must have a protected ACL; the native
        # guardian verifies it and pins its ancestry before creating private data.
        root =
          try do
            System.fetch_env!("LOCALAPPDATA")
          rescue
            _ in [ArgumentError, UnicodeConversionError] ->
              raise ArgumentError,
                    "this Windows Erlang/OTP runtime cannot safely represent the replay root"
          end

        Pnltrace.Paths.expand!(root)

      _ ->
        Pnltrace.Paths.temporary_root!()
    end
  end

  defp unix_directory!(parent, prefix, private?, callback) do
    {uid, 0} = System.cmd("id", ["-u"])
    uid = uid |> String.trim() |> String.to_integer()
    components = Path.split(parent)

    Enum.reduce(components, "", fn component, previous ->
      path = if previous == "", do: component, else: Path.join(previous, component)
      ensure_unix_directory!(path, uid)
      path
    end)

    stat = File.lstat!(parent)
    shared_temporary? = private? and stat.uid == 0 and band(stat.mode, 0o1000) != 0

    unless band(stat.mode, 0o022) == 0 or shared_temporary?,
      do: unsafe!(parent)

    stage = Path.join(parent, prefix <> random_name())
    File.mkdir!(stage)

    # Creation follows the caller's umask/default ACL. Validate the resulting
    # stage before either financial writes or recursive cleanup can use it.
    try do
      ensure_unix_directory!(stage, uid)
    rescue
      error ->
        # An unsafe stage is not ours to traverse. Remove it only if still empty.
        File.rmdir(stage)
        reraise error, __STACKTRACE__
    end

    try do
      if private?, do: File.chmod!(stage, 0o700)
      callback.(stage)
    after
      # The verified ancestry excludes entry replacement by other identities.
      File.rm_rf!(stage)
    end
  end

  defp ensure_unix_directory!(path, uid) do
    case File.lstat(path) do
      {:error, :enoent} ->
        case File.mkdir(path) do
          :ok ->
            :ok

          {:error, :eexist} ->
            :ok

          {:error, reason} ->
            raise File.Error, reason: reason, action: "create protected store", path: path
        end

        ensure_unix_directory!(path, uid)

      {:ok, stat} ->
        trusted_owner? = stat.uid in [0, uid]
        sticky_root? = stat.uid == 0 and band(stat.mode, 0o1000) != 0

        unless stat.type == :directory and trusted_owner? and
                 (band(stat.mode, 0o022) == 0 or sticky_root?),
               do: unsafe!(path)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "validate staging ancestor", path: path
    end
  end

  defp windows_directory!(parent, prefix, private?, callback) do
    stage = Path.join(parent, prefix <> random_name())

    powershell =
      Path.join([
        System.fetch_env!("SystemRoot"),
        "System32",
        "WindowsPowerShell",
        "v1.0",
        "powershell.exe"
      ])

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
          Enum.map(
            [
              {"PNLTRACE_STAGE_PARENT", Base.encode64(parent)},
              {"PNLTRACE_STAGE_NAME", Base.encode64(Path.basename(stage))},
              {"PNLTRACE_STAGE_PRIVATE", to_string(private?)}
            ],
            fn {key, value} -> {String.to_charlist(key), String.to_charlist(value)} end
          )
      ])

    try do
      await_ready!(port, "", System.monotonic_time(:millisecond) + 30_000)

      try do
        callback.(stage)
      after
        # Never traverse a stage pathname if its guardian has exited. In that
        # exceptional case leave data behind rather than risk unconfined cleanup.
        unless Port.info(port), do: unsafe!(stage)
        File.rm_rf!(stage)
        # Let the guardian release handles and remove private compiler scratch
        # before returning, instead of racing its process-exit cleanup.
        Port.command(port, "\n")
        await_closed!(port, System.monotonic_time(:millisecond) + 30_000)
      end
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp await_ready!(port, pending, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        pending = pending <> data

        if String.contains?(pending, "pnltrace-stage-ready"),
          do: :ok,
          else: await_ready!(port, pending, deadline)

      {^port, {:exit_status, _}} ->
        raise ArgumentError, "unsafe staging directory: native ACL/ancestry validation failed"
    after
      remaining -> raise ArgumentError, "staging guardian startup timed out"
    end
  end

  defp random_name, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp await_closed!(port, deadline) do
    receive do
      {^port, {:data, _}} -> await_closed!(port, deadline)
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:exit_status, _}} -> raise ArgumentError, "staging guardian cleanup failed"
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        raise ArgumentError, "staging guardian cleanup timed out"
    end
  end

  defp unsafe!(path), do: raise(ArgumentError, "unsafe staging directory: #{path}")
end
