defmodule Pnltrace.Viewer.Stats do
  @moduledoc false

  @components ~w(position_pnl signal_pnl execution_pnl fees net_execution_pnl explained_pnl)
  @totals ~w(recorded_pnl explained_pnl residual)
  @position_fields ~w(instrument strategy signal opening_quantity opening_mark closing_mark closing_quantity) ++
                     @components
  @fill_fields ~w(instrument strategy signal fill_id quantity fill_price reference_price) ++
                 @components

  @trace_fields ~w(decision_ms arrival_ms fill_ms decision_quote arrival_quote decision_to_arrival_pnl arrival_to_fill_pnl unattributed_execution_pnl markouts)

  @doc "Summarizes the decoded result of a verified snapshot. Monetary values are integer cents."
  def summary(result) do
    positions = result["positions"]
    fills = result["fills"]
    by_scrip = group_totals(positions, fills, "instrument")

    best_scrip = Enum.min_by(by_scrip, &{-&1["explained_pnl"], &1["instrument"]}, fn -> nil end)
    worst_scrip = Enum.min_by(by_scrip, &{&1["explained_pnl"], &1["instrument"]}, fn -> nil end)

    result
    |> Map.take(["calculation_version" | @totals])
    |> Map.merge(fill_totals(fills))
    |> Map.merge(%{
      "components" => Map.take(result["components"], @components),
      "by_scrip" => by_scrip,
      "by_strategy" => group_totals(positions, fills, "strategy"),
      "best_scrip" => best_scrip,
      "worst_scrip" => worst_scrip
    })
  end

  @doc "Compares two decoded verified results. Deltas are right minus left."
  def compare(left, right) do
    positions = row_diff(left["positions"], right["positions"], @position_fields, &position_key/1)
    components = movements(left["components"], right["components"], @components)

    versions = [left["calculation_version"], right["calculation_version"]]
    tracing = Enum.all?(versions, &(&1 in ["2", "3"]))
    fields = if tracing, do: @fill_fields ++ @trace_fields, else: @fill_fields
    fields = if versions == ["3", "3"], do: ["parent_id" | fields], else: fields

    %{
      "movements" => Map.put(movements(left, right, @totals), "components", components),
      "positions" => positions,
      "fills" => row_diff(left["fills"], right["fills"], fields, & &1["fill_id"]),
      "notes" => [
        period_note(left, right),
        scope_note(positions),
        version_note(left["calculation_version"], right["calculation_version"])
      ]
    }
  end

  defp group_totals(positions, fills, field) do
    fills_by_group = Enum.group_by(fills, & &1[field])

    positions
    |> Enum.group_by(& &1[field])
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {group, group_positions} ->
      components =
        Map.new(@components, fn component ->
          {component, Enum.reduce(group_positions, 0, &(&1[component] + &2))}
        end)

      fills_by_group
      |> Map.get(group, [])
      |> fill_totals()
      |> Map.merge(%{
        field => group,
        "components" => components,
        "explained_pnl" => components["explained_pnl"]
      })
    end)
  end

  defp fill_totals(fills) do
    {buy, sell, execution, reference} =
      Enum.reduce(fills, {0, 0, 0, 0}, fn fill, {buy, sell, execution, reference} ->
        quantity = fill["quantity"]
        fill_value = abs(quantity) * fill["fill_price"]
        reference_value = abs(quantity) * fill["reference_price"]

        buy = if quantity > 0, do: buy + fill_value, else: buy
        sell = if quantity < 0, do: sell + fill_value, else: sell
        execution = if reference_value > 0, do: execution + fill["execution_pnl"], else: execution

        {buy, sell, execution, reference + reference_value}
      end)

    %{
      "fill_count" => length(fills),
      "gross_buy_value" => buy,
      "gross_sell_value" => sell,
      "execution_reference_notional" => reference,
      "execution_bps" => format_bps(execution, reference)
    }
  end

  defp format_bps(_execution, 0), do: nil

  defp format_bps(execution, reference) do
    # Scale to hundredths of a basis point and round halves away from zero.
    hundredths = div(abs(execution) * 1_000_000 + div(reference, 2), reference)
    sign = if execution < 0 and hundredths != 0, do: "-", else: ""
    fraction = hundredths |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")
    sign <> Integer.to_string(div(hundredths, 100)) <> "." <> fraction
  end

  defp position_key(row), do: {row["instrument"], row["strategy"], row["signal"]}

  defp row_diff(left_rows, right_rows, fields, key) do
    left = Map.new(left_rows, &{key.(&1), Map.take(&1, fields)})
    right = Map.new(right_rows, &{key.(&1), Map.take(&1, fields)})
    keys = left |> Map.merge(right) |> Map.keys() |> Enum.sort(:desc)

    Enum.reduce(keys, %{"added" => [], "removed" => [], "changed" => []}, fn key, diff ->
      case {left[key], right[key]} do
        {nil, row} ->
          Map.update!(diff, "added", &[row | &1])

        {row, nil} ->
          Map.update!(diff, "removed", &[row | &1])

        {row, row} ->
          diff

        {before, after_row} ->
          changes =
            movements(before, after_row, Enum.reject(fields, &(before[&1] == after_row[&1])))

          changed = %{"left" => before, "right" => after_row, "changes" => changes}
          Map.update!(diff, "changed", &[changed | &1])
      end
    end)
  end

  defp movements(left, right, fields) do
    Map.new(fields, &{&1, movement(left[&1], right[&1])})
  end

  defp movement(left, right) when is_integer(left) and is_integer(right),
    do: %{"left" => left, "right" => right, "delta" => right - left}

  defp movement(left, right), do: %{"left" => left, "right" => right}

  defp period_note(
         %{"calculation_version" => left, "reporting_period" => period},
         %{"calculation_version" => right, "reporting_period" => period}
       )
       when left in ["2", "3"] and right in ["2", "3"],
       do: "The captured reporting periods match."

  defp period_note(%{"calculation_version" => left}, %{"calculation_version" => right})
       when left in ["2", "3"] and right in ["2", "3"],
       do: raise(ArgumentError, "snapshots cover different reporting periods")

  defp period_note(_left, _right),
    do: "Version 1 ledgers omit the reporting period. Confirm the period from the source ledgers."

  defp scope_note(%{"added" => [], "removed" => []}),
    do: "Position keys match. Confirm that both ledgers cover the same portfolio scope."

  defp scope_note(_positions),
    do:
      "Position keys differ. Verify whether the differences reflect a change in portfolio scope."

  defp version_note(version, version), do: "Both snapshots use calculation version #{version}."

  defp version_note(left, right),
    do:
      "Calculation versions differ (left #{left}, right #{right}). Review the calculation changes before interpreting these movements."
end
