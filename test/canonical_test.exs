defmodule Pnltrace.CanonicalTest do
  use ExUnit.Case, async: true
  alias Pnltrace.Canonical
  @position "P\tACME\tstrategy\tsignal\t00010\t10000\t10100\n"
  @trade "T\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t0\n"

  test "checks the header before subsequent rows and bounds each field split" do
    assert_raise ArgumentError, ~r/header/, fn ->
      Canonical.normalize!("V\t2\t0\n" <> String.duplicate("x", 4097))
    end

    for row <- ["P\t" <> String.duplicate("\t", 100), "T\t" <> String.duplicate("\t", 100)] do
      assert_raise ArgumentError, ~r/field count/, fn ->
        Canonical.normalize!("V\t1\t0\n" <> row)
      end
    end
  end

  test "bounds record bytes, identifier bytes and data rows inclusively" do
    header = "V\t1\t" <> String.duplicate("0", Canonical.max_record_bytes() - 4)
    assert Canonical.normalize!(header) == "V\t1\t0\n"
    assert Canonical.normalize!(header <> "\r\n") == "V\t1\t0\n"
    assert_raise ArgumentError, ~r/record byte/, fn -> Canonical.normalize!(header <> "0") end

    id = String.duplicate("é", div(Canonical.max_identifier_bytes(), 2))
    assert Canonical.normalize!("V\t1\t0\nP\t#{id}\ts\tg\t0\t0\t0\n")

    assert_raise ArgumentError, ~r/identifier byte/, fn ->
      Canonical.normalize!("V\t1\t0\nP\t#{id}x\ts\tg\t0\t0\t0\n")
    end

    ledger =
      "V\t1\t0\n" <>
        Enum.map_join(1..Canonical.max_rows(), fn i -> "P\tI#{i}\ts\tg\t0\t0\t0\n" end)

    assert length(Canonical.parse!(ledger).positions) == Canonical.max_rows()

    assert_raise ArgumentError, ~r/row count/, fn ->
      Canonical.normalize!(ledger <> "P\textra\ts\tg\t0\t0\t0\n")
    end
  end

  test "rejects decimal magnitude before conversion and preserves bounded leading zeros" do
    zeros = String.duplicate("0", 4000)

    for {token, expected} <- [
          {"+" <> zeros <> "9223372036854775807", "9223372036854775807"},
          {"-" <> zeros <> "9223372036854775808", "-9223372036854775808"},
          {"-" <> zeros, "0"}
        ] do
      assert Canonical.normalize!("V\t1\t" <> token) == "V\t1\t" <> expected <> "\n"
    end

    assert_raise ArgumentError, ~r/signed 64-bit/, fn ->
      Canonical.normalize!("V\t1\t" <> String.duplicate("9", 4000))
    end
  end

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

  test "accepts empty ledgers and exactly one optional final LF or CRLF" do
    for ending <- ["", "\n", "\r\n"] do
      assert Canonical.normalize!("V\t1\t-0" <> ending) == "V\t1\t0\n"
    end

    for input <- [
          "",
          "\n",
          "V\t1\t0\r",
          "V\t1\t0\n\n",
          "V\t1\t0\r\n\r\n",
          "V\t1\t0\n" <> @position <> "\n",
          "V\t1\t0\rP\tA\ts\tg\t0\t0\t0",
          "\uFEFFV\t1\t0\n"
        ] do
      assert_raise ArgumentError, fn -> Canonical.normalize!(input) end
    end
  end

  test "rejects malformed record shapes and repeated version rows" do
    for row <- [
          "V\t1\t0",
          "X\t1\t0",
          "P\tA\ts\tg\t0\t0",
          "P\tA\ts\tg\t0\t0\t0\textra",
          "T\tACME\tstrategy\tsignal\tf\t1\t0\t0",
          "T\tACME\tstrategy\tsignal\tf\t1\t0\t0\t0\textra",
          "P\tA\ts\tg\t0\t0\t0\t",
          " "
        ] do
      assert_raise ArgumentError, fn ->
        Canonical.normalize!("V\t1\t0\n" <> @position <> row <> "\n")
      end
    end

    for header <- ["V\t01\t0", "V\t+1\t0", "V\t1", "V\t1\t0\textra"] do
      assert_raise ArgumentError, fn -> Canonical.normalize!(header) end
    end
  end

  test "enforces signed int64 grammar for every numeric column" do
    records = [
      {"V\t1\t0", [2]},
      {"P\tACME\tstrategy\tsignal\t0\t0\t0", [4, 5, 6]},
      {"T\tACME\tstrategy\tsignal\tf\t1\t0\t0\t0", [5, 6, 7, 8]}
    ]

    for {record, columns} <- records,
        column <- columns,
        invalid <- [
          "",
          "+",
          "-",
          "--1",
          "+-1",
          " 1",
          "1 ",
          "1.0",
          "1e2",
          "0x10",
          "１",
          "9223372036854775808",
          "-9223372036854775809"
        ] do
      row = record |> String.split("\t") |> List.replace_at(column, invalid) |> Enum.join("\t")

      input =
        case String.first(record) do
          "V" -> row
          "P" -> "V\t1\t0\n" <> row
          "T" -> "V\t1\t0\n" <> @position <> row
        end

      assert_raise ArgumentError, fn -> Canonical.normalize!(input) end
    end
  end

  test "normalizes int64 boundaries, leading zeros and signed zero in every numeric field" do
    max = "9223372036854775807"
    min = "-9223372036854775808"

    input =
      "V\t1\t#{min}\nP\tA\ts\tg\t#{min}\t+000#{max}\t-000\n" <>
        "T\tA\ts\tg\tf\t#{min}\t-0\t+000#{max}\t#{min}"

    assert Canonical.normalize!(input) ==
             "V\t1\t#{min}\nP\tA\ts\tg\t#{min}\t#{max}\t0\n" <>
               "T\tA\ts\tg\tf\t#{min}\t0\t#{max}\t#{min}\n"

    assert Canonical.normalize!("V\t1\t+000" <> max) == "V\t1\t" <> max <> "\n"
  end

  test "rejects negative marks and prices and all numeric spellings of zero fills" do
    for {record, column} <- [
          {"P\tACME\tstrategy\tsignal\t0\t0\t0", 5},
          {"P\tACME\tstrategy\tsignal\t0\t0\t0", 6},
          {"T\tACME\tstrategy\tsignal\tf\t1\t0\t0\t0", 6},
          {"T\tACME\tstrategy\tsignal\tf\t1\t0\t0\t0", 7}
        ] do
      row = record |> String.split("\t") |> List.replace_at(column, "-1") |> Enum.join("\t")

      prefix =
        if String.starts_with?(record, "P"), do: "V\t1\t0\n", else: "V\t1\t0\n" <> @position

      assert_raise ArgumentError, ~r/nonnegative/, fn -> Canonical.normalize!(prefix <> row) end
    end

    for zero <- ["0", "-0", "+000"] do
      assert_raise ArgumentError, ~r/nonzero/, fn ->
        Canonical.normalize!(
          "V\t1\t0\n" <> @position <> "T\tACME\tstrategy\tsignal\tf\t#{zero}\t0\t0\t0"
        )
      end
    end
  end

  test "validates every identifier without trimming spaces or normalizing Unicode" do
    for column <- [1, 2, 3, 4],
        invalid <- ["", <<0>>, <<31>>, <<127>>, "\u0080", "\u009F", <<0x80>>, <<0xE2, 0x82>>] do
      trade =
        "T\tACME\tstrategy\tsignal\tf\t1\t0\t0\t0"
        |> String.split("\t")
        |> List.replace_at(column, invalid)
        |> Enum.join("\t")

      assert_raise ArgumentError, fn ->
        Canonical.normalize!("V\t1\t0\n" <> @position <> trade)
      end
    end

    input =
      "V\t1\t0\nP\té\ts\tg\t0\t0\t0\nP\té\ts\tg\t0\t0\t0\n" <>
        "P\t \ts\tg\t0\t0\t0\nP\t😀\ts\tg\t0\t0\t0\n"

    assert Canonical.normalize!(input) ==
             "V\t1\t0\nP\t \ts\tg\t0\t0\t0\nP\té\ts\tg\t0\t0\t0\n" <>
               "P\té\ts\tg\t0\t0\t0\nP\t😀\ts\tg\t0\t0\t0\n"
  end

  test "fill IDs are unique across keys and records sort by each key field and ID" do
    positions = "P\tA\ts\tb\t0\t0\t0\nP\tA\ts\ta\t0\t0\t0\nP\tA\tr\tz\t0\t0\t0\n"
    trades = "T\tA\ts\ta\tz\t1\t0\t0\t0\nT\tA\ts\ta\ta\t-1\t0\t0\t0\n"
    input = "V\t1\t0\n" <> trades <> positions
    expected_positions = "P\tA\tr\tz\t0\t0\t0\nP\tA\ts\ta\t0\t0\t0\nP\tA\ts\tb\t0\t0\t0\n"
    expected_trades = "T\tA\ts\ta\ta\t-1\t0\t0\t0\nT\tA\ts\ta\tz\t1\t0\t0\t0\n"
    assert Canonical.normalize!(input) == "V\t1\t0\n" <> expected_positions <> expected_trades

    assert_raise ArgumentError, ~r/duplicate fill ID/, fn ->
      Canonical.normalize!(input <> "T\tA\tr\tz\ta\t1\t0\t0\t0\n")
    end
  end

  test "canonicalizes mixed v2 records by legacy keys and quote instrument, time and UTF-8 ID" do
    input =
      "V\t2\t+01\tUSD\t+00100\t200\n" <>
        "Q\tACME\té\t10\t101\tsource 1\n" <>
        "T\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t0\t30\t50\t100\n" <>
        "Q\tACME\tfuture\t+000200\t0\tsource 2\n" <>
        @position <>
        "Q\tOTHER\tzero\t0\t01\t信号\n" <>
        "Q\tACME\tz\t10\t1\tsource 1\n"

    expected =
      "V\t2\t1\tUSD\t100\t200\n" <>
        "P\tACME\tstrategy\tsignal\t10\t10000\t10100\n" <>
        "T\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t0\t30\t50\t100\n" <>
        "Q\tACME\tz\t10\t1\tsource 1\n" <>
        "Q\tACME\té\t10\t101\tsource 1\n" <>
        "Q\tACME\tfuture\t200\t0\tsource 2\n" <>
        "Q\tOTHER\tzero\t0\t1\t信号\n"

    assert Canonical.normalize!(String.replace(input, "\n", "\r\n")) == expected
    assert Canonical.normalize!(expected) == expected
  end

  test "validates v2 reporting periods, trade timestamp bounds and quote identifiers" do
    for header <- [
          "V\t2\t0\tusd\t0\t1",
          "V\t2\t0\tEU\t0\t1",
          "V\t2\t0\tＡBC\t0\t1",
          "V\t2\t0\tUSD\t-1\t1",
          "V\t2\t0\tUSD\t0\t0",
          "V\t2\t0\tUSD\t2\t1",
          "V\t2\t0\tUSD\t0\t9223372036854775808"
        ] do
      assert_raise ArgumentError, fn -> Canonical.normalize!(header) end
    end

    ledger = "V\t2\t0\tUSD\t100\t200\n" <> @position
    trade = String.trim_trailing(@trade, "\n")

    for times <- [
          "",
          "\t-1\t50\t100",
          "\t51\t50\t100",
          "\t50\t101\t100",
          "\t50\t51\t99",
          "\t50\t51\t200"
        ] do
      assert_raise ArgumentError, fn -> Canonical.normalize!(ledger <> trade <> times) end
    end

    for quote <- [
          "Q\tACME\t\t0\t0\tsource",
          "Q\tACME\tid\t0\t0\t",
          "Q\tACME\tid\t-1\t1\tsource",
          "Q\tACME\tid\t0\t-1\tsource",
          "Q\tACME\tid\t0\t1\t\u0080"
        ] do
      assert_raise ArgumentError, fn -> Canonical.normalize!(ledger <> quote) end
    end

    ledger = ledger <> "Q\tACME\tid\t0\t0\tsource\n"

    assert_raise ArgumentError, ~r/duplicate quote ID/, fn ->
      Canonical.normalize!(ledger <> "Q\tOTHER\tid\t300\t0\tother")
    end
  end

  test "reserves markout time at the int64 boundary and counts quotes toward the row limit" do
    max = 9_223_372_036_854_775_807
    header = "V\t2\t0\tUSD\t0\t#{max}\n"
    trade = String.trim_trailing(@trade, "\n") <> "\t0\t0\t"
    assert Canonical.normalize!(header <> @position <> trade <> "#{max - 5_000}\n")

    assert_raise ArgumentError, ~r/no room for markouts/, fn ->
      Canonical.normalize!(header <> @position <> trade <> "#{max - 4_999}\n")
    end

    ledger =
      header <> Enum.map_join(1..Canonical.max_rows(), fn i -> "Q\tA\tq#{i}\t0\t0\tquote\n" end)

    assert length(Canonical.parse!(ledger).quotes) == Canonical.max_rows()

    assert_raise ArgumentError, ~r/row count/, fn ->
      Canonical.normalize!(ledger <> "P\tACME\ts\tg\t0\t0\t0")
    end
  end
end
