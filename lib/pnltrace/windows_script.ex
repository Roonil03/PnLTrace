defmodule Pnltrace.WindowsScript do
  @moduledoc false

  def command(source) do
    compressed = source |> :zlib.gzip() |> Base.encode64()

    # Keep the caller-supplied embedded script below Windows' command-line
    # length limit. Decompression uses only managed framework APIs, no files.
    """
    $stream = [IO.MemoryStream]::new([Convert]::FromBase64String('#{compressed}'))
    $gzip = [IO.Compression.GZipStream]::new($stream, [IO.Compression.CompressionMode]::Decompress)
    $reader = [IO.StreamReader]::new($gzip)
    try { $source = $reader.ReadToEnd() } finally { $reader.Dispose() }
    & ([ScriptBlock]::Create($source))
    """
    |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
    |> Base.encode64()
  end
end
