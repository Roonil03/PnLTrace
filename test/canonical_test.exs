defmodule Pnltrace.CanonicalTest do
  use ExUnit.Case, async: true
  alias Pnltrace.Canonical
  @header "V\t1\t+0\n"
  @position "P\tACME\tstrategy\tsignal\t00010\t10000\t10100\n"
  @trade "T\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t0\n"

  test "normalizes CRLF, numeric spelling and record order reproducibly" do
    input = "V\t1\t001480\n" <> @trade <> @position
    expected = "V\t1\t1480\nP\tACME\tstrategy\tsignal\t10\t10000\t10100\n" <> @trade
    assert Canonical.normalize!(String.replace(input, "\n", "\r\n")) == expected
    assert Canonical.normalize!(expected) == expected
  end

  test "rejects invalid identity, quantities, fees, unknown positions and duplicate fills" do
    good = "V\t1\t0\n" <> @position <> @trade

    inputs = [
      @header <> @position,
      "V\t2\t0\n" <> @position,
      "V\t1\t0\n" <> @trade,
      good <> @trade,
      good <> @position,
      String.replace(good, "fill_1\t5", "fill_1\t0"),
      String.replace(good, "10000\t0\n", "10000\t-1\n"),
      String.replace(good, "00010", "9223372036854775808"),
      String.replace(good, "strategy", "bad id"),
      good <> "\nP\tbroken\n"
    ]

    Enum.each(inputs, fn input ->
      assert_raise ArgumentError, fn -> Canonical.normalize!(input) end
    end)
  end
end
