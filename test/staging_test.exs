defmodule Pnltrace.StagingTest do
  use ExUnit.Case, async: false
  alias Pnltrace.Staging

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-custody-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory}
  end

  test "protected stages clean up on callback failure", %{directory: directory} do
    assert_raise RuntimeError, "calculation failed", fn ->
      Staging.with_directory!(directory, ".capture-", false, fn stage ->
        File.write!(Path.join(stage, "input.tsv"), "private")
        raise "calculation failed"
      end)
    end

    assert File.ls!(directory) == []
  end

  @tag skip: match?({:win32, _}, :os.type())
  test "rejects a shared writable capture parent before creating a stage", %{directory: directory} do
    File.chmod!(directory, 0o777)

    assert_raise ArgumentError, ~r/unsafe staging directory/, fn ->
      Staging.with_directory!(directory, ".capture-", false, fn _ ->
        flunk("must reject before writing")
      end)
    end

    assert File.ls!(directory) == []
  end

  @tag skip: match?({:win32, _}, :os.type())
  test "rejects writable ancestors even when the store itself has private mode", %{
    directory: directory
  } do
    store = Path.join(directory, "store")
    File.mkdir!(store)
    File.chmod!(store, 0o700)
    File.chmod!(directory, 0o777)

    assert_raise ArgumentError, ~r/unsafe staging directory/, fn ->
      Staging.with_directory!(store, ".capture-", false, fn _ ->
        flunk("must reject before writing")
      end)
    end

    assert File.ls!(store) == []
  end

  @tag skip: not match?({:win32, _}, :os.type())
  test "Windows rejects a rename-capable sharing policy before writing", %{directory: directory} do
    powershell!(
      """
      $acl = [IO.Directory]::GetAccessControl($env:PNLTRACE_TEST_DIRECTORY)
      $sid = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
      $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
      $acl.AddAccessRule($rule)
      [IO.Directory]::SetAccessControl($env:PNLTRACE_TEST_DIRECTORY, $acl)
      """,
      directory
    )

    assert_raise ArgumentError, ~r/unsafe staging directory/, fn ->
      Staging.with_directory!(directory, ".capture-", false, fn _ ->
        flunk("must reject before writing")
      end)
    end

    assert File.ls!(directory) == []
  end

  @tag skip: not match?({:win32, _}, :os.type())
  test "Windows capture excludes file-only inherited mutation grants", %{directory: directory} do
    powershell!(
      """
      $acl = [IO.Directory]::GetAccessControl($env:PNLTRACE_TEST_DIRECTORY)
      $sid = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
      $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, 'Modify', 'ObjectInherit', 'InheritOnly', 'Allow')
      $acl.AddAccessRule($rule)
      [IO.Directory]::SetAccessControl($env:PNLTRACE_TEST_DIRECTORY, $acl)
      """,
      directory
    )

    Staging.with_directory!(directory, ".capture-", false, fn stage ->
      Enum.each(["input.tsv", "result.json", "metadata.json"], fn name ->
        File.write!(Path.join(stage, name), "fixture", [:exclusive])
      end)

      assert_private_windows_paths!(stage, ["input.tsv", "result.json", "metadata.json"])
    end)

    assert File.ls!(directory) == []
  end

  @tag skip: match?({:win32, _}, :os.type())
  test "rejects writable creation permissions under a safe capture store", %{directory: directory} do
    File.chmod!(directory, 0o755)

    script = """
    try do
      Pnltrace.Staging.with_directory!(System.fetch_env!("PNLTRACE_TEST_DIRECTORY"), ".capture-", false, fn _ ->
        raise "unsafe callback reached"
      end)
      raise "unsafe stage accepted"
    rescue
      error in ArgumentError ->
        unless String.contains?(Exception.message(error), "unsafe staging directory"), do: reraise(error, __STACKTRACE__)
        IO.puts("unsafe stage rejected before callback")
    end
    """

    {output, status} =
      System.cmd(
        System.find_executable("sh"),
        [
          "-c",
          "umask 000; exec \"$@\"",
          "pnltrace-umask",
          System.find_executable("mix"),
          "run",
          "--no-compile",
          "-e",
          script
        ],
        env: [{"MIX_ENV", "test"}, {"PNLTRACE_TEST_DIRECTORY", directory}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "unsafe stage rejected before callback"
    assert File.ls!(directory) == []
  end

  @tag skip: not match?({:win32, _}, :os.type())
  test "Windows replay and compiler exclude writable shared TEMP and restrict both files", %{
    directory: directory
  } do
    shared = Path.join(directory, "shared-temp")
    # Compiler bootstrap cannot trust a root below replaceable shared ancestors.
    private =
      Path.join(
        System.fetch_env!("LOCALAPPDATA"),
        "pnltrace-private-fixture-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(shared)
    File.mkdir!(private)
    on_exit(fn -> File.rm_rf!(private) end)

    powershell!(
      """
      $acl = [IO.Directory]::GetAccessControl($env:PNLTRACE_TEST_DIRECTORY)
      $sid = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
      $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
      $acl.AddAccessRule($rule)
      [IO.Directory]::SetAccessControl($env:PNLTRACE_TEST_DIRECTORY, $acl)
      """,
      shared
    )

    variables = ["TEMP", "TMP", "TMPDIR", "LOCALAPPDATA"]
    previous = Map.new(variables, &{&1, System.get_env(&1)})

    try do
      Enum.each(["TEMP", "TMP", "TMPDIR"], &System.put_env(&1, shared))
      System.put_env("LOCALAPPDATA", private)
      assert Staging.replay_root!() == Pnltrace.Paths.expand!(private)

      Staging.with_directory!(Staging.replay_root!(), "pnltrace-replay-", true, fn stage ->
        assert Path.dirname(stage) == Pnltrace.Paths.expand!(private)
        File.write!(Path.join(stage, "input.tsv"), "verified bytes", [:exclusive])
        File.write!(Path.join(stage, ".kernel-stdout-test"), "calculation output", [:exclusive])
        assert File.ls!(shared) == []

        [compiler] =
          File.ls!(private) |> Enum.filter(&String.starts_with?(&1, "pnltrace-compiler-"))

        compiler = Path.join(private, compiler)
        assert File.ls!(compiler) == []
        assert_private_windows_paths!(compiler, [])

        assert_private_windows_paths!(stage, ["input.tsv", ".kernel-stdout-test"])
      end)

      assert File.ls!(private) == []
      assert File.ls!(shared) == []
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  @tag :integration
  @tag skip: not match?({:win32, _}, :os.type())
  test "Windows replay preserves saved bytes with a read-shared TEMP", %{directory: directory} do
    kernel = System.fetch_env!("PNLTRACE_KERNEL")
    store = Path.join(directory, "store")
    id = Pnltrace.capture!(Path.expand("examples/trades.tsv"), kernel, store)
    saved = File.read!(Path.join([store, id, "result.json"]))
    shared = Path.join(directory, "shared-temp")
    File.mkdir!(shared)

    powershell!(
      """
      $acl = [IO.Directory]::GetAccessControl($env:PNLTRACE_TEST_DIRECTORY)
      $sid = [Security.Principal.SecurityIdentifier]::new('S-1-1-0')
      $rule = [Security.AccessControl.FileSystemAccessRule]::new($sid, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
      $acl.AddAccessRule($rule)
      [IO.Directory]::SetAccessControl($env:PNLTRACE_TEST_DIRECTORY, $acl)
      """,
      shared
    )

    previous = Map.new(["TEMP", "TMP", "TMPDIR"], &{&1, System.get_env(&1)})

    try do
      Enum.each(Map.keys(previous), &System.put_env(&1, shared))
      assert Pnltrace.replay!(id, kernel, store) == saved
      assert File.ls!(shared) == []
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp assert_private_windows_paths!(stage, names) do
    # Elevated Windows tokens can assign the Administrators group as the owner
    # of new files. The protected directory owner and all allow ACEs stay ours.
    powershell!(
      """
      $user = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
      $directory = $env:PNLTRACE_TEST_DIRECTORY
      $stageAcl = [IO.Directory]::GetAccessControl($directory)
      if ($stageAcl.GetOwner([Security.Principal.SecurityIdentifier]).Value -ne $user) { throw 'unexpected stage owner' }
      if (!$stageAcl.AreAccessRulesProtected) { throw 'inherited stage DACL' }
      $paths = @($directory) + @(#{Enum.map_join(names, ", ", &"(Join-Path $directory '#{&1}')")})
      foreach ($path in $paths) {
        $acl = if ([IO.Directory]::Exists($path)) { [IO.Directory]::GetAccessControl($path) } else { [IO.File]::GetAccessControl($path) }
        $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -ne $user -and $owner -ne 'S-1-5-32-544') { throw 'unexpected file owner' }
        $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
        foreach ($rule in $rules) {
          if ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -ne $user) { throw 'unexpected allow ACE' }
        }
      }
      """,
      stage
    )
  end

  defp powershell!(script, directory) do
    command =
      ("$ErrorActionPreference = 'Stop'; " <> script)
      |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
      |> Base.encode64()

    executable =
      Path.join([
        System.fetch_env!("SystemRoot"),
        "System32",
        "WindowsPowerShell",
        "v1.0",
        "powershell.exe"
      ])

    {output, status} =
      System.cmd(executable, ["-NoProfile", "-NonInteractive", "-EncodedCommand", command],
        env: [{"PNLTRACE_TEST_DIRECTORY", directory}],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end
end
