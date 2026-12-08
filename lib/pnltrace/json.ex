defmodule Pnltrace.JSON do
  @moduledoc false
  # Small strict JSON codec: no external runtime dependencies, no atom creation.
  def encode(value) when is_map(value) do
    "{" <>
      (value
       |> Enum.sort()
       |> Enum.map_join(",", fn {k, v} ->
         unless is_binary(k), do: raise(ArgumentError, "JSON object keys must be strings")
         encode(k) <> ":" <> encode(v)
       end)) <>
      "}"
  end

  def encode(value) when is_list(value), do: "[" <> Enum.map_join(value, ",", &encode/1) <> "]"
  def encode(value) when is_integer(value), do: Integer.to_string(value)
  def encode(true), do: "true"
  def encode(false), do: "false"
  def encode(nil), do: "null"

  def encode(value) when is_binary(value) do
    unless String.valid?(value), do: raise(ArgumentError, "JSON strings must be valid UTF-8")

    escaped =
      for <<c::utf8 <- value>>, into: "" do
        case c do
          ?" -> "\\\""
          ?\\ -> "\\\\"
          c when c < 32 -> "\\u" <> (c |> Integer.to_string(16) |> String.pad_leading(4, "0"))
          c -> <<c::utf8>>
        end
      end

    "\"" <> escaped <> "\""
  end

  def decode!(text) do
    unless is_binary(text) and String.valid?(text), do: raise(ArgumentError, "invalid JSON UTF-8")
    {value, rest} = value(skip(text))
    if skip(rest) != "", do: raise(ArgumentError, "trailing JSON data")
    value
  rescue
    _ -> raise ArgumentError, "invalid JSON"
  end

  defp skip(<<c, rest::binary>>) when c in [32, 9, 10, 13], do: skip(rest)
  defp skip(rest), do: rest
  defp value(<<?", rest::binary>>), do: string(rest, "")
  defp value(<<?{, rest::binary>>), do: object(skip(rest), %{})
  defp value(<<?[, rest::binary>>), do: array(skip(rest), [])
  defp value(<<"true", rest::binary>>), do: {true, rest}
  defp value(<<"false", rest::binary>>), do: {false, rest}
  defp value(<<"null", rest::binary>>), do: {nil, rest}

  # A leading zero ends the token. The caller rejects any following digit
  # where JSON requires a delimiter.
  defp value(<<?0, rest::binary>>), do: {0, rest}
  defp value(<<?-, ?0, rest::binary>>), do: {0, rest}

  defp value(<<digit, rest::binary>> = text) when digit in ?1..?9,
    do: integer(text, rest)

  defp value(<<?-, digit, rest::binary>> = text) when digit in ?1..?9,
    do: integer(text, rest)

  defp integer(text, remaining) do
    rest = skip_digits(remaining)
    number = binary_part(text, 0, byte_size(text) - byte_size(rest))
    {:erlang.binary_to_integer(number), rest}
  end

  defp skip_digits(<<digit, rest::binary>>) when digit in ?0..?9, do: skip_digits(rest)
  defp skip_digits(rest), do: rest

  defp string(text, acc) do
    rest = skip_unescaped(text)
    plain = binary_part(text, 0, byte_size(text) - byte_size(rest))
    # Copy plain strings so a decoded value does not retain the whole JSON input.
    acc = if acc == "", do: :binary.copy(plain), else: acc <> plain
    string_delimiter(rest, acc)
  end

  defp string_delimiter(<<?", rest::binary>>, acc), do: {acc, rest}

  defp string_delimiter(<<?\\, c, rest::binary>>, acc) when c in [?", ?\\, ?/],
    do: string(rest, acc <> <<c>>)

  defp string_delimiter(<<?\\, c, rest::binary>>, acc) when c in [?b, ?f, ?n, ?r, ?t] do
    decoded = %{?b => 8, ?f => 12, ?n => 10, ?r => 13, ?t => 9}[c]
    string(rest, acc <> <<decoded>>)
  end

  defp string_delimiter(<<?\\, ?u, hex::binary-size(4), rest::binary>>, acc) do
    true = Regex.match?(~r/\A[0-9a-fA-F]{4}\z/, hex)
    {code, ""} = Integer.parse(hex, 16)

    cond do
      code in 0xD800..0xDBFF ->
        <<?\\, ?u, low_hex::binary-size(4), tail::binary>> = rest
        true = Regex.match?(~r/\A[0-9a-fA-F]{4}\z/, low_hex)
        {low, ""} = Integer.parse(low_hex, 16)
        true = low in 0xDC00..0xDFFF
        string(tail, acc <> <<0x10000 + (code - 0xD800) * 0x400 + low - 0xDC00::utf8>>)

      code in 0xDC00..0xDFFF ->
        raise ArgumentError, "unpaired surrogate"

      true ->
        string(rest, acc <> <<code::utf8>>)
    end
  end

  # The entire input has already passed UTF-8 validation.
  defp skip_unescaped(<<c, rest::binary>>) when c >= 32 and c != ?" and c != ?\\,
    do: skip_unescaped(rest)

  defp skip_unescaped(rest), do: rest

  defp object(<<?}, rest::binary>>, acc), do: {acc, rest}

  defp object(<<?", rest::binary>>, acc) do
    {key, tail} = string(rest, "")
    if Map.has_key?(acc, key), do: raise(ArgumentError, "duplicate key")
    <<?:, tail::binary>> = skip(tail)
    {item, tail} = value(skip(tail))
    acc = Map.put(acc, key, item)

    case skip(tail) do
      <<?}, tail::binary>> ->
        {acc, tail}

      <<?,, tail::binary>> ->
        <<?", _::binary>> = skip(tail)
        object(skip(tail), acc)
    end
  end

  defp array(<<?], rest::binary>>, acc), do: {Enum.reverse(acc), rest}

  defp array(text, acc) do
    {item, tail} = value(text)

    case skip(tail) do
      <<?], tail::binary>> ->
        {Enum.reverse([item | acc]), tail}

      <<?,, tail::binary>> ->
        tail = skip(tail)
        if String.starts_with?(tail, "]"), do: raise(ArgumentError, "trailing comma")
        array(tail, [item | acc])
    end
  end
end
