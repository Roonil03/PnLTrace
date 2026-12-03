defmodule Pnltrace.PathsTest do
  use ExUnit.Case, async: false

  @unsupported_supplementary match?({:win32, _}, :os.type()) and
                               not Pnltrace.Paths.supported?("😀")

  setup do
    directory =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-paths-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    %{directory: directory}
  end

  @tag skip: not @unsupported_supplementary
  test "rejects every affected capture path before reading or writing files", %{
    directory: directory
  } do
    unsafe = Path.join(directory, "😀")
    safe = Path.join(directory, "missing")

    for arguments <- [[unsafe, safe, safe], [safe, unsafe, safe], [safe, safe, unsafe]] do
      assert_raise ArgumentError, ~r/Windows Erlang\/OTP runtime cannot safely represent/, fn ->
        apply(Pnltrace, :capture!, arguments)
      end
    end

    assert File.ls!(directory) == []
  end

  @tag skip: not @unsupported_supplementary
  test "rejects affected replay and direct kernel paths before filesystem access", %{
    directory: directory
  } do
    unsafe = Path.join(directory, "😀")
    safe = Path.join(directory, "missing")
    id = String.duplicate("a", 64)

    for arguments <- [[id, unsafe, safe], [id, safe, unsafe]] do
      assert_raise ArgumentError, ~r/Windows Erlang\/OTP runtime cannot safely represent/, fn ->
        apply(Pnltrace, :replay!, arguments)
      end
    end

    for arguments <- [[unsafe, safe], [safe, unsafe]] do
      assert_raise ArgumentError, ~r/Windows Erlang\/OTP runtime cannot safely represent/, fn ->
        apply(Pnltrace.Kernel, :run!, arguments)
      end
    end

    assert File.ls!(directory) == []
  end

  @tag skip: not @unsupported_supplementary
  test "does not read a distinct BMP filename that aliases a supplementary path", %{
    directory: directory
  } do
    collision = Path.join(directory, "\uF600.tsv")
    unsafe = Path.join(directory, "😀.tsv")
    original = "V\t1\t0\n"
    File.write!(collision, original)

    assert_raise ArgumentError, ~r/supplementary Unicode characters/, fn ->
      Pnltrace.capture!(
        unsafe,
        Path.join(directory, "missing"),
        Path.join(directory, "snapshots")
      )
    end

    assert File.read!(collision) == original
    assert File.ls!(directory) == [Path.basename(collision)]
  end

  @tag skip: not @unsupported_supplementary
  test "rejects an affected Windows replay root before reading a snapshot", %{
    directory: directory
  } do
    collision = Path.join(directory, "\uF600")
    unsafe = Path.join(directory, "😀")
    File.mkdir!(collision)
    variables = ~w(LOCALAPPDATA)
    previous = Map.new(variables, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    # OTP's environment API exposes native UTF-16 units rather than combining
    # surrogate pairs; this simulates a genuine supplementary Windows LocalAppData path.
    native = :unicode.characters_to_binary(unsafe, :utf8, {:utf16, :little})
    units = for <<unit::16-little <- native>>, do: unit
    Enum.each(variables, &:os.putenv(String.to_charlist(&1), units))

    assert_raise ArgumentError, ~r/Windows Erlang\/OTP runtime cannot safely represent/, fn ->
      Pnltrace.replay!(String.duplicate("a", 64), "missing", "missing")
    end

    assert File.ls!(collision) == []
  end
end
