defmodule Pnltrace.CanonicalTest do
  use ExUnit.Case, async: true
  alias Pnltrace.Canonical
  @position "P\tACME\tstrategy\tsignal\t00010\t10000\t10100\n"
  @trade "T\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t0\n"

  test "normalizes CRLF, numeric spelling and record order reproducibly" do
    input = "V\t1\t+001480\n" <> @trade <> @position
    expected = "V\t1\t1480\nP\tACME\tstrategy\tsignal\t10\t10000\t10100\n" <> @trade
    assert Canonical.normalize!(String.replace(input, "\n", "\r\n")) == expected
    assert Canonical.normalize!(expected) == expected
  end

  test "accepts signed rebates, plus signs and valid Unicode identifiers" do
    input =
      "V\t1\t+0\nP\té\"\\\tspace strategy\t信号\t+001\t+2\t+3\n" <>
        "T\té\"\\\tspace strategy\t信号\tfill é\t+2\t+3\t+4\t-5\n"

    expected =
      "V\t1\t0\nP\té\"\\\tspace strategy\t信号\t1\t2\t3\n" <>
        "T\té\"\\\tspace strategy\t信号\tfill é\t2\t3\t4\t-5\n"

    assert Canonical.normalize!(input) == expected
    assert Canonical.normalize!(expected) == expected
  end

  test "rejects malformed UTF-8 and control characters in identifiers" do
    for identifier <- [
          "",
          <<0>>,
          <<31>>,
          <<127>>,
          <<0xC2, 0x80>>,
          <<0xC2, 0x9F>>,
          <<0xC0, 0xAF>>,
          <<0xED, 0xA0, 0x80>>,
          <<0xF4, 0x90, 0x80, 0x80>>
        ] do
      assert_raise ArgumentError, fn ->
        Canonical.normalize!("V\t1\t0\nP\t" <> identifier <> "\ts\tg\t0\t0\t0\n")
      end
    end
  end

  test "requires consistent instrument marks across strategies and signals" do
    input = "V\t1\t0\n" <> @position
    assert Canonical.normalize!(input <> "P\tACME\tother\tother\t0\t10000\t10100\n")

    for marks <- ["9999\t10100", "10000\t10101"] do
      assert_raise ArgumentError, ~r/conflicting marks/, fn ->
        Canonical.normalize!(input <> "P\tACME\tother\tother\t0\t" <> marks <> "\n")
      end
    end
  end

  test "rejects invalid quantities, prices, unknown positions and duplicate fills" do
    good = "V\t1\t0\n" <> @position <> @trade

    inputs = [
      "V\t2\t0\n" <> @position,
      "V\t1\t0\n" <> @trade,
      good <> @trade,
      good <> @position,
      String.replace(good, "fill_1\t5", "fill_1\t0"),
      String.replace(good, "10004\t10000", "-1\t10000"),
      String.replace(good, "00010", "9223372036854775808"),
      String.replace(good, "00010", "+-1"),
      good <> "\nP\tbroken\n"
    ]

    Enum.each(inputs, fn input ->
      assert_raise ArgumentError, fn -> Canonical.normalize!(input) end
    end)
  end
end
