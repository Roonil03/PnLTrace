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
