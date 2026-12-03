defmodule Pnltrace.UnixKernelTest do
  use ExUnit.Case, async: false
  alias Pnltrace.{Kernel, Paths}

  @moduletag skip: match?({:win32, _}, :os.type())

  setup do
    directory =
      Path.join(
        Paths.unix_supervisor_root!(),
        "pnltrace-unix-test-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    previous = System.get_env("PNLTRACE_SUPERVISOR_TMPDIR")
    System.put_env("PNLTRACE_SUPERVISOR_TMPDIR", directory)

    on_exit(fn ->
      if previous,
        do: System.put_env("PNLTRACE_SUPERVISOR_TMPDIR", previous),
        else: System.delete_env("PNLTRACE_SUPERVISOR_TMPDIR")

      File.rm_rf!(directory)
    end)

    kernel = Path.join(directory, "wrapper & (kernel)")

    File.write!(
      kernel,
      """
      #!/bin/sh
      input=$1
      mode=${2:-$(cat "$input")}
      case "$mode" in
        worker-output)
          printf '%s' "$$" > "$input.worker.pid"
          sleep 0.05
          i=0
          while [ "$i" -lt 8 ]; do printf '\\000\\377A\\n'; i=$((i + 1)); done
          exit 0 ;;
        worker-closed)
          exec >/dev/null
          printf '%s' "$$" > "$input.worker.pid"
          sleep 30
          exit 0 ;;
        worker-hang)
          printf '%s' "$$" > "$input.worker.pid"
          sleep 30
          exit 0 ;;
      esac
      printf '%s' "$$" > "$input.wrapper.pid"
      case "$mode" in
        output) "$0" "$input" worker-output & ;;
        hang) "$0" "$input" worker-hang & ;;
        *) "$0" "$input" worker-closed & ;;
      esac
      while [ ! -f "$input.worker.pid" ]; do sleep 0.01; done
      printf 'done' > "$input.wrapper.done"
      if [ "$mode" = overflow ]; then
        printf '12345678901234567890123456789012345'
      fi
      if [ "$mode" = exit124 ]; then exit 124; fi
      exit 0
      """
      |> String.replace("\r\n", "\n")
    )

    File.chmod!(kernel, 0o700)
    %{directory: directory, kernel: kernel, input: Path.join(directory, "input & (literal)")}
  end

  test "a finished wrapper cannot leave worker work after overflow", context do
    File.write!(context.input, "overflow")

    assert_raise ArgumentError, "kernel stdout exceeded 32 bytes", fn ->
      Kernel.run!(context.kernel, context.input, 5_000, 32)
    end

    assert_finished!(context)
  end

  test "a wrapper exiting before its worker does not end the deadline", context do
    File.write!(context.input, "hang")

    assert_raise ArgumentError, "kernel timed out after 500 ms", fn ->
      Kernel.run!(context.kernel, context.input, 500, 32)
    end

    assert_finished!(context)
  end

  test "worker output after wrapper exit is byte exact at the limit", context do
    File.write!(context.input, "output")

    assert Kernel.run!(context.kernel, context.input, 5_000, 32) ==
             :binary.copy(<<0, 255, 65, 10>>, 8)

    assert_finished!(context)
  end

  test "completion cleans workers that closed stdout and preserves exit 124", context do
    for mode <- ["closed", "exit124"] do
      File.write!(context.input, mode)
      File.rm(context.input <> ".worker.pid")

      if mode == "closed" do
        assert Kernel.run!(context.kernel, context.input, 5_000, 32) == ""
      else
        assert_raise ArgumentError, "kernel exited with status 124", fn ->
          Kernel.run!(context.kernel, context.input, 5_000, 32)
        end
      end

      assert_finished!(context)
    end
  end

  test "owner cancellation stops a wrapper's worker and leaves no helper files", context do
    File.write!(context.input, "hang")

    {owner, monitor} =
      spawn_monitor(fn -> Kernel.run!(context.kernel, context.input, 30_000, 32) end)

    await_file!(context.input <> ".wrapper.done", System.monotonic_time(:millisecond) + 5_000)
    assert_no_helpers!(context.directory)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    assert_finished!(context)
  end

  test "concurrent calls use independent helper invocations", context do
    tasks =
      for n <- 1..4 do
        input = context.input <> Integer.to_string(n)
        File.write!(input, "output")
        Task.async(fn -> Kernel.run!(context.kernel, input, 5_000, 32) end)
      end

    for task <- tasks, do: assert(Task.await(task, 10_000) == :binary.copy(<<0, 255, 65, 10>>, 8))
    assert_no_helpers!(context.directory)
  end

  test "helper extraction rejects unsafe ancestry and symlinks before launching", context do
    File.write!(context.input, "output")
    File.chmod!(context.directory, 0o777)

    assert_raise ArgumentError, ~r/Unix supervisor temporary root requires/, fn ->
      Kernel.run!(context.kernel, context.input)
    end

    refute File.exists?(context.input <> ".wrapper.pid")
    File.chmod!(context.directory, 0o700)

    link = Path.join(context.directory, "alias")
    File.ln_s!(context.directory, link)
    System.put_env("PNLTRACE_SUPERVISOR_TMPDIR", link)

    assert_raise ArgumentError, ~r/Unix supervisor temporary root requires/, fn ->
      Kernel.run!(context.kernel, context.input)
    end

    refute File.exists?(context.input <> ".wrapper.pid")
    assert_no_helpers!(context.directory)
  end

  test "helper root policy accepts private or sticky directories with trusted owners", context do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"])
    uid = uid |> String.trim() |> String.to_integer()
    assert Paths.require_unix_supervisor_root!(context.directory, uid) == context.directory
    {_, 0} = System.cmd("/bin/chmod", ["1777", context.directory])
    assert Bitwise.band(File.lstat!(context.directory).mode, 0o1000) != 0
    assert Paths.require_unix_supervisor_root!(context.directory, uid) == context.directory

    if uid != 0 do
      assert_raise ArgumentError, ~r/Unix supervisor temporary root requires/, fn ->
        Paths.require_unix_supervisor_root!(context.directory, uid + 1)
      end
    end
  end

  defp assert_finished!(context) do
    assert File.read!(context.input <> ".wrapper.done") == "done"

    for suffix <- ["wrapper", "worker"] do
      pid = File.read!(context.input <> ".#{suffix}.pid") |> String.trim()
      await_dead!(pid, System.monotonic_time(:millisecond) + 5_000)
    end

    assert_no_helpers!(context.directory)
  end

  defp assert_no_helpers!(directory) do
    refute Enum.any?(File.ls!(directory), &String.starts_with?(&1, "pnltrace-supervisor-"))
  end

  defp await_dead!(pid, deadline) do
    {state, status} = System.cmd("ps", ["-o", "stat=", "-p", pid])
    # A terminated orphan can briefly remain a zombie pending init's reap.
    if status == 0 and not String.starts_with?(String.trim(state), "Z") do
      assert System.monotonic_time(:millisecond) < deadline,
             "fixture process still running: #{pid}"

      Process.sleep(10)
      await_dead!(pid, deadline)
    end
  end

  defp await_file!(path, deadline) do
    unless File.exists?(path) do
      assert System.monotonic_time(:millisecond) < deadline, "fixture did not start"
      Process.sleep(10)
      await_file!(path, deadline)
    end
  end
end
