defmodule Pnltrace.Canonical do
  @moduledoc "Validates and normalizes the version 1 integer TSV interchange format."
  @max_input_bytes 1_048_576
  @max_record_bytes 4096
  @max_rows 10_000
  @max_identifier_bytes 256

  def max_input_bytes, do: @max_input_bytes
  def max_record_bytes, do: @max_record_bytes
  def max_rows, do: @max_rows
  def max_identifier_bytes, do: @max_identifier_bytes

  # Fixed-size reads avoid allocating an unbounded line before validating it.
  def normalize_file!(path) do
    File.open!(path, [:read, :binary], fn device ->
      Stream.repeatedly(fn -> IO.binread(device, 4096) end)
      |> Stream.take_while(&(&1 != :eof))
      |> parse_chunks!()
      |> render!()
    end)
  end

  # Bound rereads of staged inputs, which may have changed on disk.
  def read!(path) do
    File.open!(path, [:read, :binary], fn device ->
      case IO.binread(device, @max_input_bytes + 1) do
        :eof ->
          ""

        {:error, reason} ->
          raise File.Error, reason: reason, action: "read ledger", path: path

        bytes ->
          input_size!(byte_size(bytes))
          bytes
      end
    end)
  end

  def parse!(text) when is_binary(text), do: parse_chunks!([text])
  def parse!(_), do: raise(ArgumentError, "input must be valid UTF-8")

  defp parse_chunks!(chunks) do
    {_, pending, count, recorded, positions, fills} =
      Enum.reduce(chunks, {0, "", 0, nil, [], []}, fn
        {:error, reason}, _ ->
          raise File.Error, reason: reason, action: "read ledger"

        chunk, {total, pending, count, recorded, positions, fills} ->
          total = total + byte_size(chunk)
          input_size!(total)

          {pending, count, recorded, positions, fills} =
            consume!(chunk, {pending, count, recorded, positions, fills})

          {total, pending, count, recorded, positions, fills}
      end)

    {_, count, recorded, positions, fills} =
      if pending == "" do
        {pending, count, recorded, positions, fills}
      else
        record!(pending, {"", count, recorded, positions, fills})
      end

    if count == 0, do: raise(ArgumentError, "expected V<TAB>1<TAB>recorded_pnl header")

    unique!(Enum.map(positions, &elem(&1, 0)), "position key")
    unique!(Enum.map(fills, &elem(&1, 1)), "fill ID")

    Enum.reduce(positions, %{}, fn {{instrument, _, _}, _, opening, closing}, marks ->
      current = {opening, closing}

      case Map.fetch(marks, instrument) do
        :error -> Map.put(marks, instrument, current)
        {:ok, ^current} -> marks
        _ -> raise ArgumentError, "conflicting marks for instrument"
      end
    end)

    keys = MapSet.new(Enum.map(positions, &elem(&1, 0)))

    Enum.each(fills, fn {key, _, _, _, _, _} ->
      unless MapSet.member?(keys, key), do: raise(ArgumentError, "fill has no matching position")
    end)

    %{recorded: recorded, positions: Enum.sort(positions), fills: Enum.sort(fills)}
  end

  def normalize!(text) do
    text |> parse!() |> render!()
  end

  @doc false
  def replace_reference_price!(text, fill_id, price) do
    unless is_integer(price) and price in 0..9_223_372_036_854_775_807,
      do: raise(ArgumentError, "reference price must be nonnegative signed 64-bit integer cents")

    ledger = parse!(text)

    {fills, found?} =
      Enum.map_reduce(ledger.fills, false, fn
        {key, ^fill_id, quantity, fill_price, _reference, fee}, _ ->
          {{key, fill_id, quantity, fill_price, price, fee}, true}

        fill, found? ->
          {fill, found?}
      end)

    unless found?, do: raise(ArgumentError, "fill ID is not in this snapshot")
    render!(%{ledger | fills: fills})
  end

  defp render!(%{recorded: recorded, positions: positions, fills: fills}) do
    output =
      [["V", "1", recorded]] ++
        Enum.map(positions, fn {{i, s, g}, q, o, c} -> ["P", i, s, g, q, o, c] end) ++
        Enum.map(fills, fn {{i, s, g}, id, q, p, r, f} ->
          ["T", i, s, g, id, q, p, r, f]
        end)

    canonical = Enum.map_join(output, "\n", &Enum.join(&1, "\t")) <> "\n"
    input_size!(byte_size(canonical))
    canonical
  end

  defp key!(i, s, g), do: {identifier!(i), identifier!(s), identifier!(g)}

  defp input_size!(size) do
    if size > @max_input_bytes, do: raise(ArgumentError, "input byte limit exceeded")
  end

  defp consume!(chunk, {pending, count, recorded, positions, fills}) do
    case :binary.match(chunk, "\n") do
      :nomatch ->
        pending = pending <> chunk
        # One extra byte may be the CR in a CRLF terminator.
        if byte_size(pending) > @max_record_bytes and
             not (byte_size(pending) == @max_record_bytes + 1 and String.ends_with?(pending, "\r")),
           do: raise(ArgumentError, "record byte limit exceeded")

        {pending, count, recorded, positions, fills}

      {offset, 1} ->
        <<part::binary-size(offset), "\n", rest::binary>> = chunk
        line = pending <> part

        line =
          if String.ends_with?(line, "\r"),
            do: binary_part(line, 0, byte_size(line) - 1),
            else: line

        state = record!(line, {"", count, recorded, positions, fills})
        consume!(rest, state)
    end
  end

  defp record!(line, {_, count, recorded, positions, fills}) do
    if byte_size(line) > @max_record_bytes, do: raise(ArgumentError, "record byte limit exceeded")
    if count > @max_rows, do: raise(ArgumentError, "row count limit exceeded")

    allowed =
      cond do
        count == 0 -> 3
        String.starts_with?(line, "P\t") -> 7
        String.starts_with?(line, "T\t") -> 9
        true -> 1
      end

    fields = String.split(line, "\t", parts: allowed + 1)
    if length(fields) > allowed, do: raise(ArgumentError, "record field count exceeded")

    {recorded, positions, fills} =
      case {count, fields} do
        {0, ["V", "1", value]} ->
          {integer!(value), positions, fills}

        {0, _} ->
          raise ArgumentError, "expected V<TAB>1<TAB>recorded_pnl header"

        {_, ["P", instrument, strategy, signal, quantity, opening, closing]} ->
          key = key!(instrument, strategy, signal)
          position = {key, integer!(quantity), nonnegative!(opening), nonnegative!(closing)}
          {recorded, [position | positions], fills}

        {_, ["T", instrument, strategy, signal, id, quantity, price, reference, fee]} ->
          key = key!(instrument, strategy, signal)
          id = identifier!(id)
          quantity = integer!(quantity)
          if quantity == 0, do: raise(ArgumentError, "fill quantity must be nonzero")
          fill = {key, id, quantity, nonnegative!(price), nonnegative!(reference), integer!(fee)}
          {recorded, positions, [fill | fills]}

        _ ->
          raise ArgumentError, "invalid position or trade row"
      end

    {"", count + 1, recorded, positions, fills}
  end

  defp identifier!(value) do
    if byte_size(value) > @max_identifier_bytes,
      do: raise(ArgumentError, "identifier byte limit exceeded")

    unless value != "" and valid_identifier?(value),
      do: raise(ArgumentError, "IDs must be nonempty valid UTF-8 without control characters")

    value
  end

  defp valid_identifier?(""), do: true

  defp valid_identifier?(<<code::utf8, rest::binary>>)
       when code >= 0x20 and code not in 0x7F..0x9F,
       do: valid_identifier?(rest)

  defp valid_identifier?(_), do: false

  defp integer!(value) do
    {negative, digits} =
      case value do
        <<"-", rest::binary>> -> {true, rest}
        <<"+", rest::binary>> -> {false, rest}
        _ -> {false, value}
      end

    unless Regex.match?(~r/\A[0-9]+\z/, digits), do: raise(ArgumentError, "expected an integer")
    magnitude = trim_zeros(digits)
    limit = if negative, do: "9223372036854775808", else: "9223372036854775807"

    if byte_size(magnitude) > 19 or (byte_size(magnitude) == 19 and magnitude > limit),
      do: raise(ArgumentError, "integer outside signed 64-bit range")

    # Convert at most 19 significant digits, even with many leading zeros.
    if magnitude == "",
      do: 0,
      else: String.to_integer(if negative, do: "-" <> magnitude, else: magnitude)
  end

  defp trim_zeros(<<"0", rest::binary>>), do: trim_zeros(rest)
  defp trim_zeros(value), do: value

  defp nonnegative!(value) do
    number = integer!(value)
    if number < 0, do: raise(ArgumentError, "prices and marks must be nonnegative")
    number
  end

  defp unique!(values, description) do
    if length(values) != MapSet.size(MapSet.new(values)),
      do: raise(ArgumentError, "duplicate #{description}")
  end
end
