defmodule Pnltrace.Viewer.StatsTest do
  use ExUnit.Case, async: true

  alias Pnltrace.{JSON, Result}
  alias Pnltrace.Viewer.Stats

  @max 9_223_372_036_854_775_807
  @min -9_223_372_036_854_775_808

  test "summarizes exact scrip and strategy totals and weights execution by eligible notional" do
    result =
      verified_result(
        900,
        [
          {{"A", "trend", "entry"}, 10, 1_000, 1_100},
          {{"A", "hedge", "carry"}, -1, 1_000, 1_100},
          {{"B", "trend", "entry"}, 0, 10, 50},
          {{"C", "idle", "hold"}, 1, 20, 21}
        ],
        [
          {{"A", "trend", "entry"}, "buy", 2, 1_020, 1_000, 5},
          {{"A", "hedge", "carry"}, "sell", -3, 1_060, 1_000, -2},
          {{"B", "trend", "entry"}, "zero-reference", 1, 100, 0, 3}
        ]
      )

    summary = Stats.summary(result)

    assert summary["recorded_pnl"] == 900
    assert summary["explained_pnl"] == 885
    assert summary["residual"] == 15
    assert summary["components"] == components(901, -50, 40, 6)
    assert summary["fill_count"] == 3
    assert summary["gross_buy_value"] == 2_140
    assert summary["gross_sell_value"] == 3_180
    assert summary["execution_reference_notional"] == 5_000
    assert summary["execution_bps"] == "280.00"

    assert [a, b, c] = summary["by_scrip"]
    assert {a["instrument"], a["explained_pnl"], a["fill_count"]} == {"A", 937, 2}
    assert {b["instrument"], b["explained_pnl"], b["fill_count"]} == {"B", -53, 1}
    assert {c["instrument"], c["explained_pnl"], c["fill_count"]} == {"C", 1, 0}
    assert a["execution_bps"] == "280.00"
    assert b["execution_bps"] == nil
    assert c["execution_bps"] == nil
    assert summary["best_scrip"] == a
    assert summary["worst_scrip"] == b

    assert [hedge, idle, trend] = summary["by_strategy"]

    assert {hedge["strategy"], hedge["explained_pnl"], hedge["gross_sell_value"]} ==
             {"hedge", -218, 3_180}

    assert {idle["strategy"], idle["fill_count"], idle["execution_bps"]} == {"idle", 0, nil}

    assert {trend["strategy"], trend["explained_pnl"], trend["gross_buy_value"]} ==
             {"trend", 1_102, 2_140}

    assert trend["execution_bps"] == "-200.00"
  end

  test "represents empty results and large notionals without loss of cents" do
    empty = Stats.summary(verified_result(0, [], []))
    assert empty["by_scrip"] == []
    assert empty["best_scrip"] == nil
    assert empty["worst_scrip"] == nil
    assert empty["execution_bps"] == nil

    key = {"A", "s", "g"}

    summary =
      verified_result(0, [{key, 0, @max, @max}], [{key, "wide", @max, @max, @max, 0}])
      |> Stats.summary()

    assert summary["gross_buy_value"] == @max * @max
    assert summary["execution_reference_notional"] == @max * @max
    assert summary["execution_bps"] == "0.00"
  end

  test "rounds fractional basis points and ranks tied scrips by instrument" do
    a = {"A", "s", "g"}
    b = {"B", "s", "g"}
    price = 2_000_000

    summary =
      verified_result(
        -2,
        [{b, 0, price, price}, {a, 0, price, price}],
        [{b, "b", 1, price + 1, price, 0}, {a, "a", 1, price + 1, price, 0}]
      )
      |> Stats.summary()

    assert summary["execution_bps"] == "-0.01"
    assert summary["best_scrip"]["instrument"] == "A"
    assert summary["worst_scrip"]["instrument"] == "A"
  end

  test "compares saved results by position key and fill ID with current-minus-baseline movements" do
    a = {"A", "s", "g"}
    b = {"B", "s", "g"}
    c = {"C", "s", "g"}

    left =
      verified_result(5, [{a, 1, 100, 110}, {b, -2, 10, 15}], [
        {a, "same", 1, 104, 100, 1},
        {a, "gone", -1, 106, 100, 0}
      ])

    right =
      verified_result(66, [{a, 2, 100, 112}, {c, 1, 20, 30}], [
        {a, "same", 2, 103, 100, 1},
        {a, "new", 1, 102, 100, 0}
      ])

    comparison = Stats.compare(left, right)
    assert comparison["movements"]["recorded_pnl"] == %{"left" => 5, "right" => 66, "delta" => 61}
    assert comparison["movements"]["explained_pnl"]["delta"] == 60
    assert comparison["movements"]["residual"]["delta"] == 1
    assert comparison["movements"]["components"]["execution_pnl"]["delta"] == -10
    assert comparison["movements"]["components"]["fees"]["delta"] == 0

    assert %{
             "added" => [%{"instrument" => "C"}],
             "removed" => [%{"instrument" => "B"}],
             "changed" => [%{"left" => %{"instrument" => "A"}, "changes" => position}]
           } = comparison["positions"]

    assert position["closing_quantity"] == %{"left" => 1, "right" => 5, "delta" => 4}
    assert position["opening_mark"] == nil

    assert %{
             "added" => [%{"fill_id" => "new"}],
             "removed" => [%{"fill_id" => "gone"}],
             "changed" => [%{"right" => %{"fill_id" => "same"}, "changes" => fill}]
           } = comparison["fills"]

    assert fill["fill_price"] == %{"left" => 104, "right" => 103, "delta" => -1}
    assert [period, scope, version] = comparison["notes"]
    assert period =~ "reporting period"
    assert scope =~ "Position keys differ"
    assert version =~ "calculation version 1"

    unchanged = Stats.compare(left, left)
    assert unchanged["positions"] == %{"added" => [], "removed" => [], "changed" => []}
    assert unchanged["fills"] == unchanged["positions"]
  end

  test "preserves movements outside the saved signed 64-bit range" do
    movement = Stats.compare(verified_result(@min, [], []), verified_result(@max, [], []))
    assert movement["movements"]["recorded_pnl"]["delta"] == @max - @min
  end

  test "v2 comparison traces quote-only changes and checks recorded periods" do
    base =
      verified_result(0, [{{"A", "s", "g"}, 0, 10, 10}], [{{"A", "s", "g"}, "f", 1, 10, 10, 0}])

    period = %{"start_ms" => 0, "end_ms" => 20}
    left = Map.merge(base, %{"calculation_version" => "2", "reporting_period" => period})

    right =
      update_in(left, ["fills"], fn [fill] ->
        [Map.put(fill, "arrival_quote", %{"status" => "missing", "quote" => nil})]
      end)

    comparison = Stats.compare(left, right)
    assert [changed] = comparison["fills"]["changed"]
    assert changed["changes"]["arrival_quote"]["right"]["status"] == "missing"
    assert hd(comparison["notes"]) =~ "periods match"

    assert_raise ArgumentError, ~r/different reporting periods/, fn ->
      Stats.compare(left, put_in(right, ["reporting_period", "end_ms"], 21))
    end
  end

  defp verified_result(recorded, positions, fills) do
    position_specs = Enum.sort(positions)
    fill_specs = Enum.sort(fills)
    positions_by_key = Map.new(positions, fn {key, _, _, closing} -> {key, closing} end)

    fill_rows =
      Enum.map(fill_specs, fn {key, id, quantity, price, reference, fees} ->
        signal_pnl = quantity * (positions_by_key[key] - reference)
        execution_pnl = quantity * (reference - price)

        components(0, signal_pnl, execution_pnl, fees)
        |> Map.merge(identity(key))
        |> Map.merge(%{
          "fill_id" => id,
          "quantity" => quantity,
          "fill_price" => price,
          "reference_price" => reference
        })
      end)

    fills_by_key = Enum.group_by(fill_rows, &{&1["instrument"], &1["strategy"], &1["signal"]})

    position_rows =
      Enum.map(position_specs, fn {key, quantity, opening, closing} ->
        fills = Map.get(fills_by_key, key, [])

        components(
          quantity * (closing - opening),
          sum(fills, "signal_pnl"),
          sum(fills, "execution_pnl"),
          sum(fills, "fees")
        )
        |> Map.merge(identity(key))
        |> Map.merge(%{
          "opening_quantity" => quantity,
          "opening_mark" => opening,
          "closing_mark" => closing,
          "closing_quantity" => quantity + sum(fills, "quantity")
        })
      end)

    signals =
      position_rows
      |> Enum.group_by(&{&1["strategy"], &1["signal"]})
      |> Enum.sort()
      |> Enum.map(fn {{strategy, signal}, rows} ->
        Map.merge(totals(rows), %{"strategy" => strategy, "signal" => signal})
      end)

    overall = totals(position_rows)

    result = %{
      "calculation_version" => "1",
      "recorded_pnl" => recorded,
      "explained_pnl" => overall["explained_pnl"],
      "residual" => recorded - overall["explained_pnl"],
      "components" => overall,
      "positions" => position_rows,
      "signals" => signals,
      "fills" => fill_rows
    }

    position_input =
      Enum.map(position_specs, fn {key, quantity, opening, closing} ->
        ["P" | Tuple.to_list(key)] ++ [quantity, opening, closing]
      end)

    fill_input =
      Enum.map(fill_specs, fn {key, id, quantity, price, reference, fees} ->
        ["T" | Tuple.to_list(key)] ++ [id, quantity, price, reference, fees]
      end)

    input =
      [["V", 1, recorded] | position_input ++ fill_input]
      |> Enum.map_join("", &(Enum.join(&1, "\t") <> "\n"))

    Result.validate!(JSON.encode(result), input)
  end

  defp totals(rows) do
    components(
      sum(rows, "position_pnl"),
      sum(rows, "signal_pnl"),
      sum(rows, "execution_pnl"),
      sum(rows, "fees")
    )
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

  defp identity({instrument, strategy, signal}),
    do: %{"instrument" => instrument, "strategy" => strategy, "signal" => signal}

  defp sum(rows, field), do: Enum.reduce(rows, 0, &(&1[field] + &2))
end
