defmodule Pnltrace.Canonical do
  @moduledoc "Validates and normalizes the version 1 integer TSV interchange format."
  @min -9_223_372_036_854_775_808
  @max 9_223_372_036_854_775_807

  def parse!(text) do
    unless is_binary(text) and String.valid?(text),
      do: raise(ArgumentError, "input must be valid UTF-8")

    # Remove one optional record terminator; additional newlines are empty rows.
    lines =
      text |> String.replace("\r\n", "\n") |> String.replace(~r/\n\z/, "") |> String.split("\n")

    [header | rows] = Enum.map(lines, &String.split(&1, "\t"))

    recorded =
      case header do
        ["V", "1", value] -> integer!(value)
        _ -> raise ArgumentError, "expected V<TAB>1<TAB>recorded_pnl header"
      end

    {positions, fills} =
      Enum.reduce(rows, {[], []}, fn row, {positions, fills} ->
        case row do
          ["P", instrument, strategy, signal, quantity, opening, closing] ->
            key = key!(instrument, strategy, signal)
            position = {key, integer!(quantity), nonnegative!(opening), nonnegative!(closing)}
            {[position | positions], fills}

          ["T", instrument, strategy, signal, id, quantity, price, reference, fee] ->
            key = key!(instrument, strategy, signal)
            id = identifier!(id)
            quantity = integer!(quantity)
            if quantity == 0, do: raise(ArgumentError, "fill quantity must be nonzero")

            fill =
              {key, id, quantity, nonnegative!(price), nonnegative!(reference), integer!(fee)}

            {positions, [fill | fills]}

          _ ->
            raise ArgumentError, "invalid position or trade row"
        end
      end)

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
    %{recorded: recorded, positions: positions, fills: fills} = parse!(text)

    output =
      [["V", "1", recorded]] ++
        Enum.map(positions, fn {{i, s, g}, q, o, c} -> ["P", i, s, g, q, o, c] end) ++
        Enum.map(fills, fn {{i, s, g}, id, q, p, r, f} ->
          ["T", i, s, g, id, q, p, r, f]
        end)

    Enum.map_join(output, "\n", &Enum.join(&1, "\t")) <> "\n"
  end

  defp key!(i, s, g), do: {identifier!(i), identifier!(s), identifier!(g)}

  defp identifier!(value) do
    unless value != "" and String.valid?(value) and
             Enum.all?(String.to_charlist(value), &(&1 >= 0x20 and &1 not in 0x7F..0x9F)),
           do: raise(ArgumentError, "IDs must be nonempty valid UTF-8 without control characters")

    value
  end

  defp integer!(value) do
    unless Regex.match?(~r/\A[+-]?[0-9]+\z/, value),
      do: raise(ArgumentError, "expected an integer")

    number = String.to_integer(value)

    unless number >= @min and number <= @max,
      do: raise(ArgumentError, "integer outside signed 64-bit range")

    number
  end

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
