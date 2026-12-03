# Invoked only by windows_permissions.ps1 as its first standard account.
[root] = System.argv()
{:ok, _} = Application.ensure_all_started(:crypto)
alias Pnltrace.{Canonical, JSON, Kernel, Staging}
input = Path.join([root, "public", "input.tsv"])
kernel = Path.join([root, "public", "kernel.exe"])
store = Path.join(root, "store")
private_root = Path.join(root, "private")
unsafe_store = Path.join(root, "unsafe-store")

assert_equal! = fn actual, expected, message ->
  unless actual == expected, do: raise(message)
end

# Use the selected, unmodified stock kernel as the expected byte source.
expected = Kernel.run!(kernel, input)
id = Pnltrace.capture!(input, kernel, store)

try do
  saved = File.read!(Path.join([store, id, "result.json"]))
  assert_equal!.(saved, expected, "capture differs from the selected stock kernel")
  assert_equal!.(Pnltrace.replay!(id, kernel, store), saved, "replay differs from saved bytes")
  assert_equal!.(File.ls!(store), [id], "capture left unexpected staging entries")

  try do
    Pnltrace.capture!(input, kernel, unsafe_store)
    raise "write-shared capture unexpectedly succeeded"
  rescue
    error in ArgumentError ->
      unless Exception.message(error) =~ "unsafe staging directory",
        do: reraise(error, __STACKTRACE__)
  end

  assert_equal!.(File.ls!(unsafe_store), [], "unsafe store must reject before writing")

  # Hold the production private-stage API open at a deterministic rendezvous.
  # Fixed fixture files contain real stock-kernel input/output; there is no race,
  # substitution, modified executable, or attempt to alter published results.
  Staging.with_directory!(private_root, "permissions-probe-", true, fn stage ->
    staged_input = Path.join(stage, "input.tsv")
    staged_output = Path.join(stage, "result.json")
    File.write!(staged_input, Canonical.normalize_file!(input), [:exclusive])
    output = Kernel.run!(kernel, staged_input)
    assert_equal!.(output, saved, "private fixture differs from selected stock kernel")
    File.write!(staged_output, output, [:exclusive])
    ready = Path.join([root, "protocol", "ready.json"])
    File.write!(ready, JSON.encode(%{"stage" => stage}), [:exclusive])
    release = Path.join([root, "protocol", "release"])
    deadline = System.monotonic_time(:millisecond) + 60_000

    wait = fn wait ->
      cond do
        File.exists?(release) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          raise "observer rendezvous timed out"

        true ->
          Process.sleep(100)
          wait.(wait)
      end
    end

    wait.(wait)

    assert_equal!.(
      File.read!(staged_input),
      Canonical.normalize_file!(input),
      "fixture input changed"
    )

    assert_equal!.(File.read!(staged_output), saved, "fixture output changed")
  end)

  assert_equal!.(File.ls!(private_root), [], "private staging/compiler scratch did not clean up")
after
  # Only the creator can access the private snapshot DACL. Delete its three
  # fixed files and empty directory without a recursive walk or ACL changes.
  snapshot = Path.join(store, id)

  for name <- ["input.tsv", "result.json", "metadata.json"],
      do: File.rm!(Path.join(snapshot, name))

  File.rmdir!(snapshot)
end

assert_equal!.(File.ls!(store), [], "creator snapshot cleanup did not complete")

File.write!(
  Path.join([root, "protocol", "producer-passed"]),
  "stock capture/replay; unsafe-store denial; non-admin; cleanup",
  [:exclusive]
)
