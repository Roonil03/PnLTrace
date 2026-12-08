defmodule Pnltrace.Canonical do
  @moduledoc "Validates and normalizes the integer TSV interchange format."
  @max_fill_time 9_223_372_036_854_775_807 - 5_000
  @header_error "expected V<TAB>1<TAB>recorded_pnl or V<TAB>2<TAB>recorded_pnl<TAB>currency<TAB>start_ms<TAB>end_ms header"
  @immutable_reference "Reference-price previews are unavailable for calculation version 2 because they use retained quote evidence."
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
    {_, {pending, count, ledger}} =
      Enum.reduce(chunks, {0, {"", 0, nil}}, fn
        {:error, reason}, _ ->
          raise File.Error, reason: reason, action: "read ledger"

        chunk, {total, state} ->
          total = total + byte_size(chunk)
          input_size!(total)
          {total, consume!(chunk, state)}
      end)

    {_, count, ledger} =
      if pending == "" do
        {pending, count, ledger}
      else
        record!(pending, {"", count, ledger})
      end

    if count == 0, do: raise(ArgumentError, @header_error)

    %{positions: positions, fills: fills, quotes: quotes} = ledger
    unique!(Enum.map(quotes, &elem(&1, 2)), "quote ID")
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

    %{
      ledger
      | positions: Enum.sort(positions),
        fills: Enum.sort(fills),
        quotes: Enum.sort(quotes)
    }
  end

  def normalize!(text) do
    text |> parse!() |> render!()
  end

  @doc false
  def parse_canonical!(text) do
    ledger = parse!(text)

    unless text == render!(ledger),
      do: raise(ArgumentError, "snapshot input is not canonical")

    ledger
  end

  @doc false
  def require_editable_reference!("1"), do: :ok
  def require_editable_reference!("2"), do: raise(ArgumentError, @immutable_reference)

  @doc false
  def replace_reference_price!(text, fill_id, price) do
    ledger = parse!(text)
    require_editable_reference!(ledger.version)

    unless is_integer(price) and price in 0..9_223_372_036_854_775_807,
      do: raise(ArgumentError, "reference price must be nonnegative signed 64-bit integer cents")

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

  defp render!(ledger) do
    output =
      [header_fields(ledger)] ++
        Enum.map(ledger.positions, fn {{i, s, g}, q, o, c} -> ["P", i, s, g, q, o, c] end) ++
        Enum.map(ledger.fills, fn {{i, s, g}, id, q, p, r, f} ->
          ["T", i, s, g, id, q, p, r, f] ++ Map.get(ledger.fill_times, id, [])
        end) ++
        Enum.map(ledger.quotes, fn {instrument, time, id, price, source} ->
          ["Q", instrument, id, time, price, source]
        end)

    canonical = Enum.map_join(output, "\n", &Enum.join(&1, "\t")) <> "\n"
    input_size!(byte_size(canonical))
    canonical
  end

  defp header_fields(%{version: "1", recorded: recorded}), do: ["V", "1", recorded]

  defp header_fields(%{
         version: "2",
         recorded: recorded,
         currency: currency,
         period: {start, finish}
       }),
       do: ["V", "2", recorded, currency, start, finish]

  defp key!(i, s, g), do: {identifier!(i), identifier!(s), identifier!(g)}

  defp input_size!(size) do
    if size > @max_input_bytes, do: raise(ArgumentError, "input byte limit exceeded")
  end

  defp consume!(chunk, {pending, count, ledger}) do
    case :binary.match(chunk, "\n") do
      :nomatch ->
        pending = pending <> chunk
        # One extra byte may be the CR in a CRLF terminator.
        if byte_size(pending) > @max_record_bytes and
             not (byte_size(pending) == @max_record_bytes + 1 and String.ends_with?(pending, "\r")),
           do: raise(ArgumentError, "record byte limit exceeded")

        {pending, count, ledger}

      {offset, 1} ->
        <<part::binary-size(offset), "\n", rest::binary>> = chunk
        line = pending <> part

        line =
          if String.ends_with?(line, "\r"),
            do: binary_part(line, 0, byte_size(line) - 1),
            else: line

        state = record!(line, {"", count, ledger})
        consume!(rest, state)
    end
  end

  defp record!(line, {_, count, ledger}) do
    if byte_size(line) > @max_record_bytes, do: raise(ArgumentError, "record byte limit exceeded")
    if count > @max_rows, do: raise(ArgumentError, "row count limit exceeded")

    allowed = field_limit(line, ledger)
    fields = String.split(line, "\t", parts: allowed + 1)
    if length(fields) > allowed, do: raise(ArgumentError, "record field count exceeded")
    {"", count + 1, parse_record!(fields, ledger)}
  end

  defp field_limit(_, nil), do: 6
  defp field_limit(<<"P\t", _::binary>>, _), do: 7
  defp field_limit(<<"T\t", _::binary>>, %{version: "2"}), do: 12
  defp field_limit(<<"T\t", _::binary>>, _), do: 9
  defp field_limit(<<"Q\t", _::binary>>, %{version: "2"}), do: 6
  defp field_limit(_, _), do: 1

  defp parse_record!(["V", "1", recorded], nil), do: new_ledger("1", recorded)

  defp parse_record!(["V", "2", recorded, currency, start, finish], nil) do
    unless Regex.match?(~r/\A[A-Z]{3}\z/, currency),
      do: raise(ArgumentError, "currency must be three uppercase ASCII letters")

    start = timestamp!(start)
    finish = timestamp!(finish)
    unless start < finish, do: raise(ArgumentError, "reporting period start must precede end")

    new_ledger("2", recorded)
    |> Map.merge(%{currency: currency, period: {start, finish}})
  end

  defp parse_record!(_, nil), do: raise(ArgumentError, @header_error)

  defp parse_record!(["P", i, s, g, quantity, opening, closing], ledger) do
    key = key!(i, s, g)
    position = {key, integer!(quantity), nonnegative!(opening), nonnegative!(closing)}
    %{ledger | positions: [position | ledger.positions]}
  end

  defp parse_record!(["T", i, s, g, id, quantity, price, reference, fee | timestamps], ledger) do
    key = key!(i, s, g)
    id = identifier!(id)
    quantity = integer!(quantity)
    if quantity == 0, do: raise(ArgumentError, "fill quantity must be nonzero")
    fill = {key, id, quantity, nonnegative!(price), nonnegative!(reference), integer!(fee)}
    fill_times = put_fill_times!(ledger, id, timestamps)
    %{ledger | fills: [fill | ledger.fills], fill_times: fill_times}
  end

  defp parse_record!(["Q", instrument, id, timestamp, price, source], %{version: "2"} = ledger) do
    quote =
      {identifier!(instrument), timestamp!(timestamp), identifier!(id), nonnegative!(price),
       identifier!(source)}

    %{ledger | quotes: [quote | ledger.quotes]}
  end

  defp parse_record!(_, _), do: raise(ArgumentError, "invalid position, trade or quote row")

  defp new_ledger(version, recorded) do
    %{
      version: version,
      recorded: integer!(recorded),
      positions: [],
      fills: [],
      fill_times: %{},
      quotes: []
    }
  end

  defp put_fill_times!(%{version: "1", fill_times: times}, _, []), do: times

  defp put_fill_times!(%{period: {start, finish}, fill_times: times}, id, [
         decision,
         arrival,
         fill
       ]) do
    decision = timestamp!(decision)
    arrival = timestamp!(arrival)
    fill = timestamp!(fill)

    unless decision <= arrival and arrival <= fill,
      do: raise(ArgumentError, "trade timestamps must satisfy decision <= arrival <= fill")

    unless start <= fill and fill < finish,
      do: raise(ArgumentError, "fill timestamp must be inside reporting period")

    if fill > @max_fill_time,
      do: raise(ArgumentError, "fill timestamp leaves no room for markouts")

    Map.put(times, id, [decision, arrival, fill])
  end

  defp put_fill_times!(_, _, _), do: raise(ArgumentError, "invalid trade timestamp fields")

  defp timestamp!(value) do
    number = integer!(value)
    if number < 0, do: raise(ArgumentError, "timestamps must be nonnegative")
    number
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
