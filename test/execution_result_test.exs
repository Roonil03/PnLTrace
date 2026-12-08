defmodule Pnltrace.ExecutionResultTest do
  use ExUnit.Case, async: true
  alias Pnltrace.{JSON, Result}

  @input """
  V	2	60	USD	200	250
  P	A	s	g	2	100	120
  P	B	s	g	0	100	105
  T	A	s	g	buy	3	110	105	2	150	175	200
  T	B	s	g	sell	-2	100	102	-1	151	201	210
  Q	A	a	50	1	early
  Q	A	é	50	105	chosen
  Q	A	arrival	175	108	book
  Q	A	a-fill	200	109	book
  Q	B	b-decision	100	103	book
  Q	B	b-fill	210	99	book
  Q	A	mark1	250	114	book
  Q	B	mark2	1210	98	book
  """

  test "binds execution and markout evidence to the version 2 ledger" do
    result = result()
    assert Result.validate!(JSON.encode(result), @input) == result

    assert_raise ArgumentError, ~r/result schema/, fn ->
      Result.validate!(JSON.encode(Map.put(result, "calculation_version", "1")), @input)
    end

    for changed <- [
          Map.put(result, "currency", "EUR"),
          put_in(result, ["reporting_period", "end_ms"], 251),
          put_in(result, ["execution_attribution", "covered_quantity"], 4),
          put_in(result, ["execution_attribution", "unattributed_execution_pnl"], -5),
          put_in(result, ["markouts", "1000", "pnl"], 5),
          put_in(result, ["markouts", "5000", "missing_quantity"], 5)
        ] do
      assert_raise ArgumentError, fn -> Result.validate!(JSON.encode(changed), @input) end
    end
  end

  test "rejects unbound, altered, and omitted fill evidence even when totals still reconcile" do
    original = result()
    [buy, sell] = original["fills"]

    for changed <- [
          Map.put(buy, "decision_ms", 151),
          put_in(buy, ["decision_quote", "quote"], quote_row("a", 50, 1, "early")),
          put_in(buy, ["decision_quote", "quote", "time_ms"], 51),
          put_in(buy, ["arrival_quote", "quote", "price"], 109),
          put_in(buy, ["arrival_quote", "quote", "source"], "unretained"),
          Map.merge(buy, %{"decision_to_arrival_pnl" => -6, "arrival_to_fill_pnl" => -9}),
          put_in(buy, ["markouts", "1000", "status"], "ok")
        ] do
      assert_raise ArgumentError, ~r/does not match ledger quotes/, fn ->
        Result.validate!(JSON.encode(%{original | "fills" => [changed, sell]}), @input)
      end
    end

    for changed <- [
          put_in(sell, ["decision_quote", "status"], "ok"),
          put_in(sell, ["arrival_quote", "quote"], nil),
          Map.delete(sell, "arrival_to_fill_pnl"),
          put_in(
            sell,
            ["markouts", "100"],
            evidence("ok", quote_row("b-fill", 210, 99, "book"), 2)
          ),
          update_in(sell, ["markouts", "5000"], &Map.delete(&1, "pnl"))
        ] do
      assert_raise ArgumentError, ~r/does not match ledger quotes/, fn ->
        Result.validate!(JSON.encode(%{original | "fills" => [buy, changed]}), @input)
      end
    end
  end

  test "rejects incorrect pricing even when legacy rows and totals reconcile" do
    original = result()
    [a, b] = original["positions"]
    aggregate = components(41, 39, -19, 1)

    changed =
      Map.merge(original, %{
        "components" => aggregate,
        "explained_pnl" => 60,
        "residual" => 0,
        "positions" => [Map.merge(a, components(41, 45, -15, 2)), b],
        "signals" => [Map.merge(%{"strategy" => "s", "signal" => "g"}, aggregate)]
      })

    assert_raise ArgumentError, ~r/position P&L does not match ledger prices/, fn ->
      Result.validate!(JSON.encode(changed), @input)
    end
  end

  test "rejects a split product, markout product, or coverage count that exceeds int64" do
    max = 9_223_372_036_854_775_807
    min = -max - 1
    header = "V\t2\t0\tUSD\t0\t1\nP\tA\ts\tg\t0\t0\t0\n"

    for {quantities, quotes} <- [
          {[min], ""},
          {[max, -1], ""},
          {[max],
           "Q\tA\tarrival\t0\t2\tbook\nQ\tA\tdecision\t0\t0\tbook\nQ\tA\tz\t100\t2\tbook\n"}
        ] do
      trades =
        Enum.map_join(Enum.with_index(quantities), fn {q, i} ->
          "T\tA\ts\tg\t#{i}\t#{q}\t0\t0\t0\t0\t0\t0\n"
        end)

      value = zero_result(quantities)

      assert_raise ArgumentError, ~r/overflow/, fn ->
        Result.validate!(JSON.encode(value), header <> trades <> quotes)
      end
    end

    split_ledger =
      "V\t2\t0\tUSD\t1\t2\nP\tA\ts\tg\t0\t0\t0\n" <>
        "T\tA\ts\tg\t0\t#{max}\t0\t0\t0\t0\t1\t1\n" <>
        "Q\tA\tdecision\t0\t0\tbook\nQ\tA\tarrival\t1\t2\tbook\n"

    value = put_in(zero_result([max]), ["reporting_period"], %{"start_ms" => 1, "end_ms" => 2})

    assert_raise ArgumentError, ~r/overflow/, fn ->
      Result.validate!(JSON.encode(value), split_ledger)
    end
  end

  defp result do
    aggregate = components(40, 39, -19, 1)
    first_mark = quote_row("mark1", 250, 114, "book")
    second_mark = quote_row("mark2", 1210, 98, "book")

    buy =
      Map.merge(fill("A", "buy", 3, 110, 105, components(0, 45, -15, 2)), %{
        "decision_ms" => 150,
        "arrival_ms" => 175,
        "fill_ms" => 200,
        "decision_quote" => evidence("ok", quote_row("é", 50, 105, "chosen")),
        "arrival_quote" => evidence("ok", quote_row("arrival", 175, 108, "book")),
        "decision_to_arrival_pnl" => -9,
        "arrival_to_fill_pnl" => -6,
        "unattributed_execution_pnl" => 0,
        "markouts" => %{
          "100" => evidence("ok", first_mark, 12),
          "1000" => evidence("stale", first_mark, nil),
          "5000" => evidence("stale", first_mark, nil)
        }
      })

    sell =
      Map.merge(fill("B", "sell", -2, 100, 102, components(0, -6, -4, -1)), %{
        "decision_ms" => 151,
        "arrival_ms" => 201,
        "fill_ms" => 210,
        "decision_quote" => evidence("mismatch", quote_row("b-decision", 100, 103, "book")),
        "arrival_quote" => evidence("stale", quote_row("b-decision", 100, 103, "book")),
        "decision_to_arrival_pnl" => nil,
        "arrival_to_fill_pnl" => nil,
        "unattributed_execution_pnl" => -4,
        "markouts" => %{
          "100" => evidence("missing", nil, nil),
          "1000" => evidence("ok", second_mark, 4),
          "5000" => evidence("stale", second_mark, nil)
        }
      })

    %{
      "calculation_version" => "2",
      "recorded_pnl" => 60,
      "explained_pnl" => 59,
      "residual" => 1,
      "currency" => "USD",
      "reporting_period" => %{"start_ms" => 200, "end_ms" => 250},
      "components" => aggregate,
      "positions" => [
        position("A", 2, 5, 100, 120, components(40, 45, -15, 2)),
        position("B", 0, -2, 100, 105, components(0, -6, -4, -1))
      ],
      "signals" => [Map.merge(%{"strategy" => "s", "signal" => "g"}, aggregate)],
      "fills" => [buy, sell],
      "execution_attribution" => %{
        "decision_to_arrival_pnl" => -9,
        "arrival_to_fill_pnl" => -6,
        "unattributed_execution_pnl" => -4,
        "covered_quantity" => 3,
        "uncovered_quantity" => 2
      },
      "markouts" => %{
        "100" => markout_totals(12, 3, 2, 0),
        "1000" => markout_totals(4, 2, 0, 3),
        "5000" => markout_totals(0, 0, 0, 5)
      }
    }
  end

  defp zero_result(quantities) do
    zero = components(0, 0, 0, 0)

    fills =
      Enum.with_index(quantities, fn quantity, index ->
        missing_markouts = Map.new(["100", "1000", "5000"], &{&1, evidence("missing", nil, nil)})

        Map.merge(fill("A", Integer.to_string(index), quantity, 0, 0, zero), %{
          "decision_ms" => 0,
          "arrival_ms" => 0,
          "fill_ms" => 0,
          "decision_quote" => evidence("missing", nil),
          "arrival_quote" => evidence("missing", nil),
          "decision_to_arrival_pnl" => nil,
          "arrival_to_fill_pnl" => nil,
          "unattributed_execution_pnl" => 0,
          "markouts" => missing_markouts
        })
      end)

    signal = Map.merge(%{"strategy" => "s", "signal" => "g"}, zero)

    %{
      "calculation_version" => "2",
      "recorded_pnl" => 0,
      "explained_pnl" => 0,
      "residual" => 0,
      "currency" => "USD",
      "reporting_period" => %{"start_ms" => 0, "end_ms" => 1},
      "components" => zero,
      "positions" => [position("A", 0, Enum.sum(quantities), 0, 0, zero)],
      "signals" => [signal],
      "fills" => fills
    }
  end

  defp fill(instrument, id, quantity, price, reference, components) do
    Map.merge(components, %{
      "instrument" => instrument,
      "strategy" => "s",
      "signal" => "g",
      "fill_id" => id,
      "quantity" => quantity,
      "fill_price" => price,
      "reference_price" => reference
    })
  end

  defp position(instrument, opening, closing, opening_mark, closing_mark, components) do
    Map.merge(components, %{
      "instrument" => instrument,
      "strategy" => "s",
      "signal" => "g",
      "opening_quantity" => opening,
      "closing_quantity" => closing,
      "opening_mark" => opening_mark,
      "closing_mark" => closing_mark
    })
  end

  defp components(position, signal, execution, fees) do
    %{
      "position_pnl" => position,
      "signal_pnl" => signal,
      "execution_pnl" => execution,
      "fees" => fees,
      "net_execution_pnl" => execution - fees,
      "explained_pnl" => position + signal + execution - fees
    }
  end

  defp quote_row(id, time, price, source),
    do: %{"quote_id" => id, "time_ms" => time, "price" => price, "source" => source}

  defp evidence(status, quote), do: %{"status" => status, "quote" => quote}
  defp evidence(status, quote, pnl), do: Map.put(evidence(status, quote), "pnl", pnl)

  defp markout_totals(pnl, covered, missing, stale) do
    %{
      "pnl" => pnl,
      "covered_quantity" => covered,
      "missing_quantity" => missing,
      "stale_quantity" => stale
    }
  end
end
