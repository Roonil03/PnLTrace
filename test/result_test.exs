defmodule Pnltrace.ResultTest do
  use ExUnit.Case, async: true
  alias Pnltrace.{JSON, Result}

  @min -9_223_372_036_854_775_808
  @max 9_223_372_036_854_775_807

  @input "V\t1\t1460\nP\tACME\tstrategy\tsignal\t10\t10000\t10100\nT\tACME\tstrategy\tsignal\tfill_1\t5\t10004\t10000\t20\n"

  test "accepts a result bound to input with reconciled details" do
    value = result()
    assert Result.validate!(JSON.encode(value), @input) == value
  end

  test "accepts legacy raw bidirectional controls produced by the original executable" do
    identity = "ACME\u202Eשלום"
    input = String.replace(@input, "ACME", identity)
    saved = result() |> JSON.encode() |> String.replace("ACME", identity)
    assert String.contains?(saved, "\u202E")
    assert hd(Result.validate!(saved, input)["positions"])["instrument"] == identity
  end

  test "requires the supported calculation version as a JSON string" do
    for version <- [nil, 1, true, "", "01", "2", [], %{}] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(Map.put(result(), "calculation_version", version)), @input)
      end
    end

    assert_raise ArgumentError, fn ->
      Result.validate!(JSON.encode(Map.delete(result(), "calculation_version")), @input)
    end
  end

  test "requires exact JSON field types and complete component objects" do
    original = result()

    for field <- ["recorded_pnl", "explained_pnl", "residual"],
        value <- [nil, true, "1460", [], %{}] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(Map.put(original, field, value)), @input)
      end
    end

    for field <- ["positions", "signals", "fills"], value <- [nil, true, "[]", %{}, [nil], [1]] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(Map.put(original, field, value)), @input)
      end
    end

    for field <- Map.keys(original["components"]),
        value <- [nil, true, "0", @min - 1, @max + 1] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(put_in(original, ["components", field], value)), @input)
      end
    end

    for field <- Map.keys(original["components"]) do
      assert_raise ArgumentError, fn ->
        Result.validate!(
          JSON.encode(Map.update!(original, "components", &Map.delete(&1, field))),
          @input
        )
      end
    end

    for value <- [nil, true, 1, "result", []] do
      assert_raise ArgumentError, fn -> Result.validate!(JSON.encode(value), @input) end
    end
  end

  test "requires every position, signal and fill identity and ledger field exactly" do
    original = result()

    fields = %{
      "positions" => [
        "instrument",
        "strategy",
        "signal",
        "opening_quantity",
        "opening_mark",
        "closing_mark"
      ],
      "signals" => ["strategy", "signal"],
      "fills" => [
        "instrument",
        "strategy",
        "signal",
        "fill_id",
        "quantity",
        "fill_price",
        "reference_price",
        "fees"
      ]
    }

    for {array, fields} <- fields, field <- fields, value <- [nil, true, "different", 0] do
      changed = Map.put(original, array, [Map.put(hd(original[array]), field, value)])
      assert_raise ArgumentError, fn -> Result.validate!(JSON.encode(changed), @input) end
    end
  end

  test "accepts signed 64-bit boundaries and rejects out-of-range result scalars" do
    for boundary <- [@min, @max] do
      empty = empty_result(boundary)
      assert Result.validate!(JSON.encode(empty), "V\t1\t#{boundary}\n") == empty

      {input, value} = position_result(boundary)
      assert Result.validate!(JSON.encode(value), input) == value
    end

    for outside <- [@min - 1, @max + 1], field <- ["recorded_pnl", "explained_pnl", "residual"] do
      assert_raise ArgumentError, fn ->
        Result.validate!(JSON.encode(Map.put(result(), field, outside)), @input)
      end
    end
  end

  test "checks intermediate arithmetic and residual overflow" do
    for aggregate <- [
          components(@max, 1, -1, 0),
          components(@min, -1, 1, 0),
          components(0, 0, @min, 1),
          components(0, 0, @max, -1)
        ] do
      aggregate = Map.merge(aggregate, %{"net_execution_pnl" => 0, "explained_pnl" => 0})

      assert_raise ArgumentError, ~r/overflow/, fn ->
        Result.validate!(JSON.encode(Map.put(result(), "components", aggregate)), @input)
      end
    end

    {input, value} = position_result(1)
    input = String.replace(input, "V\t1\t1\n", "V\t1\t#{@min}\n")
    value = Map.merge(value, %{"recorded_pnl" => @min, "residual" => @max})

    assert_raise ArgumentError, ~r/overflow/, fn ->
      Result.validate!(JSON.encode(value), input)
    end
  end

  test "checks closing quantity at every fill even when later fills offset overflow" do
    {_, value} = position_result(0)
    zero = components(0, 0, 0, 0)
    key = Map.take(hd(value["positions"]), ["instrument", "strategy", "signal"])

    fills =
      Enum.map([{"a", 1}, {"b", -1}], fn {id, quantity} ->
        Map.merge(
          key,
          Map.merge(zero, %{
            "fill_id" => id,
            "quantity" => quantity,
            "fill_price" => 0,
            "reference_price" => 0
          })
        )
      end)

    position =
      Map.merge(hd(value["positions"]), %{
        "opening_quantity" => @max,
        "closing_quantity" => @max,
        "closing_mark" => 0
      })

    value = Map.merge(value, %{"positions" => [position], "fills" => fills})

    input =
      "V\t1\t0\nP\tACME\tstrategy\tsignal\t#{@max}\t0\t0\n" <>
        "T\tACME\tstrategy\tsignal\ta\t1\t0\t0\t0\n" <>
        "T\tACME\tstrategy\tsignal\tb\t-1\t0\t0\t0\n"

    assert_raise ArgumentError, ~r/overflow/, fn ->
      Result.validate!(JSON.encode(value), input)
    end
  end

  test "reconciles shared signals across positions and rejects intermediate aggregate overflow" do
    for amounts <- [[1, 2, 3], [@max, 1, -1]] do
      {input, value} = three_positions(amounts)

      if amounts == [1, 2, 3] do
        assert Result.validate!(JSON.encode(value), input) == value

        changed =
          Map.update!(value, "signals", fn [signal] ->
            [Map.merge(signal, components(5, 0, 0, 0))]
          end)

        assert_raise ArgumentError, ~r/detail totals/, fn ->
          Result.validate!(JSON.encode(changed), input)
        end
      else
        assert_raise ArgumentError, ~r/overflow/, fn ->
          Result.validate!(JSON.encode(value), input)
        end
      end
    end
  end

  test "binds and reconciles kernel amounts without duplicating pricing calculations" do
    original = result()
    arbitrary = components(1001, 500, -20, 20)

    value =
      Map.merge(original, %{
        "explained_pnl" => 1461,
        "residual" => -1,
        "components" => arbitrary,
        "positions" => [Map.merge(hd(original["positions"]), arbitrary)],
        "signals" => [Map.merge(hd(original["signals"]), arbitrary)]
      })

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

  defp empty_result(recorded) do
    %{
      "calculation_version" => "1",
      "recorded_pnl" => recorded,
      "explained_pnl" => 0,
      "residual" => recorded,
      "components" => components(0, 0, 0, 0),
      "positions" => [],
      "signals" => [],
      "fills" => []
    }
  end

  defp position_result(quantity) do
    key = %{"instrument" => "ACME", "strategy" => "strategy", "signal" => "signal"}
    aggregate = components(quantity, 0, 0, 0)

    value =
      Map.merge(empty_result(quantity), %{
        "explained_pnl" => quantity,
        "residual" => 0,
        "components" => aggregate,
        "positions" => [
          Map.merge(
            key,
            Map.merge(aggregate, %{
              "opening_quantity" => quantity,
              "closing_quantity" => quantity,
              "opening_mark" => 0,
              "closing_mark" => 1
            })
          )
        ],
        "signals" => [Map.merge(Map.take(key, ["strategy", "signal"]), aggregate)]
      })

    {"V\t1\t#{quantity}\nP\tACME\tstrategy\tsignal\t#{quantity}\t0\t1\n", value}
  end

  defp three_positions(amounts) do
    aggregate = components(Enum.sum(amounts), 0, 0, 0)

    positions =
      Enum.zip(["A", "B", "C"], amounts)
      |> Enum.map(fn {instrument, quantity} ->
        {_, value} = position_result(quantity)
        Map.put(hd(value["positions"]), "instrument", instrument)
      end)

    value =
      Map.merge(empty_result(Enum.sum(amounts)), %{
        "explained_pnl" => Enum.sum(amounts),
        "residual" => 0,
        "components" => aggregate,
        "positions" => positions,
        "signals" => [Map.merge(%{"strategy" => "strategy", "signal" => "signal"}, aggregate)]
      })

    input =
      "V\t1\t#{Enum.sum(amounts)}\n" <>
        Enum.map_join(positions, "", fn position ->
          "P\t#{position["instrument"]}\tstrategy\tsignal\t#{position["opening_quantity"]}\t0\t1\n"
        end)

    {input, value}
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
