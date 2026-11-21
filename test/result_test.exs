defmodule Pnltrace.ResultTest do
  use ExUnit.Case, async: true
  alias Pnltrace.{JSON, Result}

  @input "V\t1\t1460\nP\tACME\tstrategy\tsignal\t10\t10000\t10100\nT\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t20\n"

  test "accepts a result bound to input with reconciled details" do
    value = result()
    assert Result.validate!(JSON.encode(value), @input) == value
  end

  test "rejects stale recorded P&L, identities, quantities, marks and fill details" do
    for input <- [
          String.replace(@input, "1460", "1461"),
          String.replace(@input, "ACME", "OTHER"),
          String.replace(@input, "signal", "different"),
          String.replace(@input, "fill_1", "fill_2"),
          String.replace(@input, "\t10\t", "\t11\t"),
          String.replace(@input, "\t10000\t10100", "\t9999\t10100"),
          String.replace(@input, "\t10100\n", "\t10101\n"),
          String.replace(@input, "fill_1\t5", "fill_1\t6"),
          String.replace(@input, "10004\t10000", "10005\t10000"),
          String.replace(@input, "10004\t10000", "10004\t10001"),
          String.replace(@input, "\t20\n", "\t-20\n")
        ] do
      assert_raise ArgumentError, fn -> Result.validate!(JSON.encode(result()), input) end
    end
  end

  test "rejects absent or duplicated position, signal and fill rows" do
    for field <- ["positions", "signals", "fills"],
        rows <- [[], List.duplicate(hd(result()[field]), 2)] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(Map.put(result(), field, rows)), @input)
      end
    end
  end

  test "reconciles component arithmetic, closing quantities and detail aggregates" do
    original = result()

    bad_results = [
      put_in(original, ["components", "explained_pnl"], 1461),
      put_in(original, ["components", "net_execution_pnl"], -39),
      Map.put(original, "explained_pnl", 1461),
      Map.put(original, "residual", 1),
      Map.put(original, "positions", [Map.put(hd(original["positions"]), "closing_quantity", 14)]),
      Map.put(original, "positions", [
        Map.merge(hd(original["positions"]), components(1000, 501, -20, 20))
      ]),
      Map.put(original, "signals", [
        Map.merge(hd(original["signals"]), components(1001, 500, -20, 20))
      ]),
      Map.put(original, "components", components(1000, 501, -20, 20)),
      Map.put(original, "fills", [Map.merge(hd(original["fills"]), components(1, 500, -20, 20))]),
      Map.put(original, "components", components(9_223_372_036_854_775_807, 1, -20, 20)),
      Map.put(original, "fills", [%{}])
    ]

    Enum.each(bad_results, fn value ->
      assert_raise ArgumentError, fn -> Result.validate!(JSON.encode(value), @input) end
    end)
  end

  defp result do
    key = %{"instrument" => "ACME", "strategy" => "strategy", "signal" => "signal"}
    aggregate = components(1000, 500, -20, 20)

    %{
      "calculation_version" => "1",
      "recorded_pnl" => 1460,
      "explained_pnl" => 1460,
      "residual" => 0,
      "components" => aggregate,
      "positions" => [
        Map.merge(
          key,
          Map.merge(aggregate, %{
            "opening_quantity" => 10,
            "closing_quantity" => 15,
            "opening_mark" => 10000,
            "closing_mark" => 10100
          })
        )
      ],
      "signals" => [Map.merge(Map.take(key, ["strategy", "signal"]), aggregate)],
      "fills" => [
        Map.merge(
          key,
          Map.merge(components(0, 500, -20, 20), %{
            "fill_id" => "fill_1",
            "quantity" => 5,
            "fill_price" => 10004,
            "reference_price" => 10000
          })
        )
      ]
    }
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
end
