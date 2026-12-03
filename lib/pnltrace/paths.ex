defmodule Pnltrace.Paths do
  @moduledoc false

  def expand!(path) do
    expanded = Path.expand(path)

    if match?({:win32, _}, :os.type()) and not valid_windows_path?(expanded) do
      raise ArgumentError, "Windows paths must be valid UTF-8 without NUL bytes"
    end

    unless supported?(expanded) do
      raise ArgumentError,
            "this Windows Erlang/OTP runtime cannot safely represent the path; " <>
              "use paths without supplementary Unicode characters: #{inspect(expanded)}"
    end

    expanded
  end

  def supported?(path) when is_binary(path) do
    if match?({:win32, _}, :os.type()) do
      valid_windows_path?(path) and
        (not Enum.any?(String.to_charlist(path), &(&1 > 0xFFFF)) or
           windows_encoding_matches?(path))
    else
      true
    end
  end

  def temporary_root! do
    root =
      try do
        System.tmp_dir!()
      rescue
        error in [ArgumentError, UnicodeConversionError] ->
          if match?({:win32, _}, :os.type()) do
            raise ArgumentError,
                  "this Windows Erlang/OTP runtime cannot safely represent the temporary " <>
                    "directory path; use TEMP/TMP paths without supplementary Unicode characters"
          else
            reraise error, __STACKTRACE__
          end
      end

    expand!(root)
  end

  def unix_supervisor_root! do
    # Executable extraction needs an ancestry whose entries cannot be replaced
    # by other accounts. Do not inherit an arbitrary shared TMPDIR boundary.
    default = if :os.type() == {:unix, :darwin}, do: "/private/tmp", else: "/tmp"
    root = System.get_env("PNLTRACE_SUPERVISOR_TMPDIR") || default
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"])
    require_unix_supervisor_root!(root, uid |> String.trim() |> String.to_integer())
  end

  @doc false
  def require_unix_supervisor_root!(root, uid) do
    root = Path.expand(root)

    root
    |> Path.split()
    |> Enum.scan(fn part, parent -> Path.join(parent, part) end)
    |> Enum.each(fn path ->
      case File.lstat(path) do
        {:ok, %{type: :directory, uid: owner, mode: mode}} when owner == 0 or owner == uid ->
          unless Bitwise.band(mode, 0o022) == 0 or Bitwise.band(mode, 0o1000) != 0,
            do: unsafe_supervisor_root!()

        _ ->
          unsafe_supervisor_root!()
      end
    end)

    root
  end

  defp unsafe_supervisor_root!,
    do:
      raise(
        ArgumentError,
        "Unix supervisor temporary root requires directories owned by the caller or root, " <>
          "no symlinks, and no group/other write access without the sticky bit; " <>
          "set PNLTRACE_SUPERVISOR_TMPDIR to a trusted executable filesystem"
      )

  defp valid_windows_path?(path),
    do: String.valid?(path) and not String.contains?(path, <<0>>)

  defp windows_encoding_matches?(path) do
    # Some OTP Windows releases truncate supplementary scalars to 16 bits. That
    # aliases distinct filenames, so compare the runtime's conversion before any
    # filesystem access. This internal encoder is used only as a capability probe;
    # an absent or changed encoder fails closed rather than risking an alias.
    expected = :unicode.characters_to_binary(path, :utf8, {:utf16, :little})

    is_binary(expected) and :prim_file.internal_name2native(path) == expected <> <<0, 0>>
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
