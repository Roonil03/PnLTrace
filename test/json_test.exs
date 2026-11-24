defmodule Pnltrace.JSONTest do
  use ExUnit.Case, async: true
  alias Pnltrace.JSON

  test "round trips nested metadata, unicode and escaped controls without atom creation" do
    value = %{"name" => "quote\"\\\n\t", "unicode" => "λ😀", "values" => [true, nil, -123, %{}]}
    assert JSON.decode!(JSON.encode(value)) == value
    assert JSON.decode!("\"\\uD83D\\uDE00\"") == "😀"
  end

  test "rejects malformed or ambiguous JSON" do
    for text <- [
          "01",
          "-01",
          "+1",
          "1.5",
          "1e0",
          "NaN",
          "Infinity",
          "[1,]",
          "[1 2]",
          "{\"x\":1,}",
          "{\"x\":1,\"x\":2}",
          "{\"x\":1,\"\\u0078\":2}",
          "{1:2}",
          "{\"x\" 1}",
          "\"\\uD800\"",
          "\"\\uDC00\"",
          "\"\\uD800\\u0041\"",
          "\"\\uZZZZ\"",
          "\"\\x41\"",
          "true garbage",
          "truefalse",
          "null null",
          "",
          "[",
          "{",
          "\"unterminated",
          "\"\n\""
        ] do
      assert_raise ArgumentError, fn -> JSON.decode!(text) end
    end
  end

  test "preserves exact JSON types and integer precision" do
    assert JSON.decode!(" \r\n\t[true,false,null,\"1\",-0,9223372036854775808] \t") ===
             [true, false, nil, "1", 0, 9_223_372_036_854_775_808]

    assert JSON.decode!("\"\\u0000\\b\\f\\n\\r\\t\\/\"") == <<0, 8, 12, 10, 13, 9, ?/>>
    assert JSON.decode!("\"\\uDBFF\\uDFFF\"") == <<0x10FFFF::utf8>>
  end

  test "rejects malformed UTF-8 rather than dropping bytes during encoding" do
    for bytes <- [<<0x80>>, <<0xC0, 0xAF>>, <<0xED, 0xA0, 0x80>>, <<0xF4, 0x90, 0x80, 0x80>>] do
      assert_raise ArgumentError, fn -> JSON.decode!("\"" <> bytes <> "\"") end
      assert_raise ArgumentError, fn -> JSON.encode("a" <> bytes <> "b") end
      assert_raise ArgumentError, fn -> JSON.encode(%{bytes => "value"}) end
    end
  end

  test "requires string object keys when encoding" do
    for key <- [1, true, nil, :name, ["name"]] do
      assert_raise ArgumentError, fn -> JSON.encode(%{key => "value"}) end
    end
  end
end
