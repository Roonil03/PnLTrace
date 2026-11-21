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
          "1.5",
          "[1,]",
          "{\"x\":1,}",
          "{\"x\":1,\"x\":2}",
          "\"\\uD800\"",
          "true garbage",
          "\"\n\""
        ] do
      assert_raise ArgumentError, fn -> JSON.decode!(text) end
    end
  end
end
