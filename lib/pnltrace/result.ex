defmodule Pnltrace.Result do
  @moduledoc false
  alias Pnltrace.{Canonical, JSON}
  @min -9_223_372_036_854_775_808
  @max 9_223_372_036_854_775_807
  @amounts ["position_pnl", "signal_pnl", "execution_pnl", "fees"]
  @components @amounts ++ ["net_execution_pnl", "explained_pnl"]
  @position_fields [
    "instrument",
    "strategy",
    "signal",
    "opening_quantity",
    "opening_mark",
    "closing_mark"
  ]
  @fill_fields [
    "instrument",
    "strategy",
    "signal",
    "fill_id",
    "quantity",
    "fill_price",
    "reference_price",
    "fees"
  ]

  def validate!(result, input) do
    value = JSON.decode!(result)
    ledger = Canonical.parse!(input)

    unless is_map(value) and value["calculation_version"] == "1" and
             Enum.all?(["recorded_pnl", "explained_pnl", "residual"], &integer?(value[&1])) and
             Enum.all?(["positions", "signals", "fills"], &is_list(value[&1])),
           do: invalid!("invalid kernel result schema")

    unless value["recorded_pnl"] == ledger.recorded,
      do: invalid!("kernel result does not match input recorded P&L")

    fills = value["fills"]
    positions = value["positions"]
    signals = value["signals"]
    Enum.each(fills ++ positions ++ signals, &validate_components!/1)
    validate_components!(value["components"])

    expected_fills =
      Enum.map(ledger.fills, fn {{i, s, g}, id, q, p, r, f} ->
        %{
          "instrument" => i,
          "strategy" => s,
          "signal" => g,
          "fill_id" => id,
          "quantity" => q,
          "fill_price" => p,
          "reference_price" => r,
          "fees" => f
        }
      end)

    unless Enum.map(fills, &Map.take(&1, @fill_fields)) == expected_fills,
      do: invalid!("kernel fill details do not match input")

    Enum.each(fills, fn fill ->
      unless fill["position_pnl"] == 0, do: invalid!("fill position P&L must be zero")
    end)

    expected_positions =
      Enum.map(ledger.positions, fn {{i, s, g}, q, o, c} ->
        %{
          "instrument" => i,
          "strategy" => s,
          "signal" => g,
          "opening_quantity" => q,
          "opening_mark" => o,
          "closing_mark" => c
        }
      end)

    unless Enum.map(positions, &Map.take(&1, @position_fields)) == expected_positions,
      do: invalid!("kernel position details do not match input")

    fills_by_position = Enum.group_by(fills, &position_key/1)

    Enum.each(positions, fn position ->
      details = Map.get(fills_by_position, position_key(position), [])
      closing = Enum.reduce(details, position["opening_quantity"], &checked!(&1["quantity"] + &2))

      unless integer?(position["closing_quantity"]) and position["closing_quantity"] == closing,
        do: invalid!("kernel closing quantity does not reconcile")

      reconcile!(position, details, ["signal_pnl", "execution_pnl", "fees"])
    end)

    expected_signals =
      ledger.positions
      |> Enum.map(fn {{_, s, g}, _, _, _} -> %{"strategy" => s, "signal" => g} end)
      |> Enum.uniq()
      |> Enum.sort_by(&{&1["strategy"], &1["signal"]})

    unless Enum.map(signals, &Map.take(&1, ["strategy", "signal"])) == expected_signals,
      do: invalid!("kernel signal details do not match input")

    positions_by_signal = Enum.group_by(positions, &signal_key/1)

    Enum.each(signals, fn signal ->
      details = Map.get(positions_by_signal, signal_key(signal), [])
      reconcile!(signal, details, @amounts)
    end)

    reconcile!(value["components"], positions, @amounts)

    unless value["explained_pnl"] == value["components"]["explained_pnl"] and
             value["residual"] == checked!(value["recorded_pnl"] - value["explained_pnl"]),
           do: invalid!("kernel result does not reconcile")

    value
  end

  @doc false
  def validate_reference_shift!(saved, preview, fill_id, price) do
    fill = Enum.find(saved["fills"], &(&1["fill_id"] == fill_id))
    position = position_key(fill)
    signal = signal_key(fill)
    shift = fill["quantity"] * (price - fill["reference_price"])
    shift_components = &shift_reference_components(&1, shift)

    expected =
      saved
      |> Map.update!("components", shift_components)
      |> Map.update!(
        "positions",
        &update_row(&1, fn row -> position_key(row) == position end, shift_components)
      )
      |> Map.update!(
        "signals",
        &update_row(&1, fn row -> signal_key(row) == signal end, shift_components)
      )
      |> Map.update!("fills", fn fills ->
        update_row(fills, &(&1["fill_id"] == fill_id), fn row ->
          row |> shift_components.() |> Map.put("reference_price", price)
        end)
      end)

    unless preview == expected,
      do:
        invalid!(
          "reference-price preview changed saved P&L outside signal and execution allocation"
        )
  end

  defp shift_reference_components(row, shift) do
    row
    |> Map.update!("signal_pnl", &(&1 - shift))
    |> Map.update!("execution_pnl", &(&1 + shift))
    |> Map.update!("net_execution_pnl", &(&1 + shift))
  end

  defp update_row(rows, matches?, update) do
    Enum.map(rows, fn row -> if matches?.(row), do: update.(row), else: row end)
  end

  defp validate_components!(value) do
    unless is_map(value) and Enum.all?(@components, &integer?(value[&1])),
      do: invalid!("invalid kernel component schema")

    net = checked!(value["execution_pnl"] - value["fees"])
    explained = checked!(checked!(value["position_pnl"] + value["signal_pnl"]) + net)

    unless value["net_execution_pnl"] == net and value["explained_pnl"] == explained,
      do: invalid!("kernel components do not reconcile")
  end

  defp reconcile!(aggregate, details, fields) do
    Enum.each(fields, fn field ->
      expected = Enum.reduce(details, 0, &checked!(&1[field] + &2))
      unless aggregate[field] == expected, do: invalid!("kernel detail totals do not reconcile")
    end)
  end

  defp position_key(row), do: {row["instrument"], row["strategy"], row["signal"]}
  defp signal_key(row), do: {row["strategy"], row["signal"]}
  defp integer?(value), do: is_integer(value) and value >= @min and value <= @max

  defp checked!(value) do
    unless integer?(value), do: invalid!("integer overflow in kernel result reconciliation")
    value
  end

  defp invalid!(message), do: raise(ArgumentError, message)
end
