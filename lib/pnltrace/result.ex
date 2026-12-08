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
  @horizons [{"100", 100}, {"1000", 1_000}, {"5000", 5_000}]
  @max_quote_age 100
  @split_fields ["decision_to_arrival_pnl", "arrival_to_fill_pnl", "unattributed_execution_pnl"]
  @execution_totals Map.new(@split_fields ++ ["covered_quantity", "uncovered_quantity"], &{&1, 0})
  @markout_totals Map.new(
                    ["pnl", "covered_quantity", "missing_quantity", "stale_quantity"],
                    &{&1, 0}
                  )
  @order_amounts ~w(intended_shares filled_shares remaining_shares filled_cost)
  @remaining_buckets %{
    "ok" => "covered_remaining_shares",
    "not_required" => "covered_remaining_shares",
    "missing" => "missing_remaining_shares",
    "stale" => "stale_remaining_shares"
  }
  @order_totals Map.new(
                  @order_amounts ++
                    Map.values(@remaining_buckets) ++ ["covered_opportunity_cost"],
                  &{&1, 0}
                )

  def validate!(result, input) do
    value = JSON.decode!(result)
    validate_value!(value, Canonical.parse!(input))
  end

  def validate_ledger!(result, ledger) do
    validate_value!(JSON.decode!(result), ledger)
  end

  defp validate_value!(value, ledger) do
    traced? = ledger.version in ["2", "3"]

    unless is_map(value) and value["calculation_version"] == ledger.version and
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
        fields = %{
          "instrument" => i,
          "strategy" => s,
          "signal" => g,
          "fill_id" => id,
          "quantity" => q,
          "fill_price" => p,
          "reference_price" => r,
          "fees" => f
        }

        if ledger.version == "3",
          do: Map.put(fields, "parent_id", Map.fetch!(ledger.fill_parents, id)),
          else: fields
      end)

    fill_fields = if ledger.version == "3", do: ["parent_id" | @fill_fields], else: @fill_fields

    unless Enum.map(fills, &Map.take(&1, fill_fields)) == expected_fills,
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

      if traced?, do: validate_prices!(position, details)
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

    if traced?, do: validate_execution!(value, ledger)

    value
  end

  defp validate_prices!(position, fills) do
    opening_mark = position["opening_mark"]
    closing_mark = position["closing_mark"]
    position_pnl = checked!(position["opening_quantity"] * (closing_mark - opening_mark))

    unless position["position_pnl"] == position_pnl,
      do: invalid!("kernel position P&L does not match ledger prices")

    Enum.each(fills, fn fill ->
      quantity = fill["quantity"]
      reference = fill["reference_price"]
      signal_pnl = checked!(quantity * (closing_mark - reference))
      execution_pnl = checked!(quantity * (reference - fill["fill_price"]))

      unless fill["signal_pnl"] == signal_pnl and fill["execution_pnl"] == execution_pnl,
        do: invalid!("kernel fill P&L does not match ledger prices")
    end)
  end

  defp validate_execution!(value, ledger) do
    {start, finish} = ledger.period

    unless value["currency"] == ledger.currency and
             value["reporting_period"] == %{"start_ms" => start, "end_ms" => finish},
           do: invalid!("kernel currency or reporting period does not match ledger")

    # Canonical quotes are already ordered by time and bytewise ID within each instrument.
    quotes =
      ledger.quotes
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {instrument, rows} -> {instrument, List.to_tuple(rows)} end)

    initial_markouts = Map.new(@horizons, fn {key, _} -> {key, @markout_totals} end)

    {execution, markouts} =
      Enum.reduce(value["fills"], {@execution_totals, initial_markouts}, fn fill,
                                                                            {execution, markouts} ->
        times = Map.fetch!(ledger.fill_times, fill["fill_id"])
        timeline = Map.get(quotes, fill["instrument"], {})
        quantity = checked!(abs(fill["quantity"]))
        {evidence, split, coverage_key} = fill_execution(fill, times, timeline)
        [_, _, fill_time] = times

        {expected_markouts, markouts} =
          fill_markouts(fill, fill_time, quantity, timeline, markouts)

        expected = evidence |> Map.merge(split) |> Map.put("markouts", expected_markouts)

        unless Map.take(fill, Map.keys(expected)) == expected,
          do: invalid!("kernel execution evidence does not match ledger quotes")

        execution =
          Enum.reduce(split, execution, fn {key, pnl}, totals ->
            add_amount!(totals, key, pnl || 0)
          end)
          |> add_amount!(coverage_key, quantity)

        {execution, markouts}
      end)

    split_total = Enum.sum(Map.values(Map.take(execution, @split_fields)))

    unless value["execution_attribution"] == execution and value["markouts"] == markouts and
             value["components"]["execution_pnl"] == split_total,
           do: invalid!("kernel execution evidence totals do not reconcile")

    if ledger.version == "3", do: validate_orders!(value, ledger, quotes)
  end

  defp validate_orders!(value, ledger, quotes) do
    fills_by_order = Enum.group_by(ledger.fills, &Map.fetch!(ledger.fill_parents, elem(&1, 1)))

    {orders, totals} =
      Enum.map_reduce(ledger.orders, @order_totals, fn order, totals ->
        {id, {instrument, _, _}, _, _, _, _, _} = order
        timeline = Map.get(quotes, instrument, {})
        order = order_result(order, Map.get(fills_by_order, id, []), timeline)

        totals =
          Enum.reduce(@order_amounts, totals, fn field, acc ->
            add_amount!(acc, field, order[field])
          end)

        bucket = Map.fetch!(@remaining_buckets, order["horizon_quote"]["status"])

        totals =
          totals
          |> add_amount!(bucket, order["remaining_shares"])
          |> add_amount!("covered_opportunity_cost", order["opportunity_cost"] || 0)

        {order, totals}
      end)

    total_cost =
      if totals["remaining_shares"] == totals["covered_remaining_shares"],
        do: checked!(totals["filled_cost"] + totals["covered_opportunity_cost"])

    unless value["orders"] == orders and
             value["implementation_shortfall"] == Map.put(totals, "total_cost", total_cost),
           do: invalid!("kernel parent orders or implementation shortfall do not match input")
  end

  defp order_result(
         {id, {instrument, strategy, signal}, side, intended, price, decision, horizon},
         fills,
         timeline
       ) do
    {filled, filled_cost} =
      Enum.reduce(fills, {0, 0}, fn {_, _, quantity, fill_price, _, _}, {shares, cost} ->
        fill_cost = checked!(quantity * (fill_price - price))
        {checked!(shares + abs(quantity)), checked!(cost + fill_cost)}
      end)

    remaining = intended - filled

    {evidence, opportunity_cost} =
      order_opportunity(side, remaining, price, decision, horizon, timeline)

    %{
      "instrument" => instrument,
      "strategy" => strategy,
      "signal" => signal,
      "parent_id" => id,
      "side" => side,
      "intended_shares" => intended,
      "filled_shares" => filled,
      "remaining_shares" => remaining,
      "decision_price" => price,
      "decision_ms" => decision,
      "horizon_ms" => horizon,
      "horizon_quote" => evidence,
      "filled_cost" => filled_cost,
      "opportunity_cost" => opportunity_cost,
      "total_cost" =>
        if(is_integer(opportunity_cost), do: checked!(filled_cost + opportunity_cost))
    }
  end

  defp order_opportunity(_, 0, _, _, _, _),
    do: {%{"status" => "not_required", "quote" => nil}, 0}

  defp order_opportunity(side, remaining, price, decision, horizon, timeline) do
    evidence = select_quote(timeline, horizon, decision - 1)

    cost =
      case evidence do
        %{"status" => "ok", "quote" => %{"price" => horizon_price}} ->
          quantity = if side == "buy", do: remaining, else: -remaining
          checked!(quantity * (horizon_price - price))

        _ ->
          nil
      end

    {evidence, cost}
  end

  defp fill_execution(fill, [decision_time, arrival_time, fill_time], timeline) do
    decision = select_quote(timeline, decision_time, -1)
    arrival = select_quote(timeline, arrival_time, -1)

    decision =
      case decision do
        %{"status" => "ok", "quote" => %{"price" => price}}
        when price != :erlang.map_get("reference_price", fill) ->
          %{decision | "status" => "mismatch"}

        _ ->
          decision
      end

    evidence = %{
      "decision_ms" => decision_time,
      "arrival_ms" => arrival_time,
      "fill_ms" => fill_time,
      "decision_quote" => decision,
      "arrival_quote" => arrival
    }

    if decision["status"] == "ok" and arrival["status"] == "ok" do
      quantity = fill["quantity"]
      arrival_price = arrival["quote"]["price"]

      split = %{
        "decision_to_arrival_pnl" =>
          checked!(quantity * (decision["quote"]["price"] - arrival_price)),
        "arrival_to_fill_pnl" => checked!(quantity * (arrival_price - fill["fill_price"])),
        "unattributed_execution_pnl" => 0
      }

      {evidence, split, "covered_quantity"}
    else
      split = %{
        "decision_to_arrival_pnl" => nil,
        "arrival_to_fill_pnl" => nil,
        "unattributed_execution_pnl" => fill["execution_pnl"]
      }

      {evidence, split, "uncovered_quantity"}
    end
  end

  defp fill_markouts(fill, fill_time, quantity, timeline, markouts) do
    Enum.map_reduce(@horizons, markouts, fn {key, horizon}, totals ->
      observation = select_quote(timeline, fill_time + horizon, fill_time)

      {pnl, bucket} =
        case observation["status"] do
          "ok" ->
            pnl =
              checked!(fill["quantity"] * (observation["quote"]["price"] - fill["fill_price"]))

            {pnl, "covered_quantity"}

          "missing" ->
            {nil, "missing_quantity"}

          "stale" ->
            {nil, "stale_quantity"}
        end

      totals =
        Map.update!(totals, key, fn aggregate ->
          aggregate |> add_amount!(bucket, quantity) |> add_amount!("pnl", pnl || 0)
        end)

      {{key, Map.put(observation, "pnl", pnl)}, totals}
    end)
    |> then(fn {observations, totals} -> {Map.new(observations), totals} end)
  end

  defp add_amount!(totals, field, amount), do: Map.update!(totals, field, &checked!(&1 + amount))

  defp select_quote(timeline, target, after_time) do
    index = quote_upper_bound(timeline, target, 0, tuple_size(timeline)) - 1

    case index >= 0 && elem(timeline, index) do
      {_, time, id, price, source} when time > after_time ->
        %{
          "status" => if(target - time > @max_quote_age, do: "stale", else: "ok"),
          "quote" => %{"quote_id" => id, "time_ms" => time, "price" => price, "source" => source}
        }

      _ ->
        %{"status" => "missing", "quote" => nil}
    end
  end

  defp quote_upper_bound(_, _, low, low), do: low

  defp quote_upper_bound(timeline, target, low, high) do
    middle = div(low + high, 2)

    if elem(elem(timeline, middle), 1) <= target do
      quote_upper_bound(timeline, target, middle + 1, high)
    else
      quote_upper_bound(timeline, target, low, middle)
    end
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
