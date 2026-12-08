# Public ledger and order shortfall

PnLTrace reconciles recorded profit or loss with the shares, prices and fees supplied by the caller. A parent order describes what the trader intended to buy or sell. A fill records what actually traded. Order shortfall measures the cost of that difference against the parent's decision price.

## Wire format

Use UTF-8 with tabs between fields. Start with a `V` row. Use LF or CRLF line endings. Write dates as nonnegative Unix milliseconds in UTC, prices and money as integer hundredths of one currency, and quantities as whole shares. Signed decimal integers must fit in 64 bits. An ID is a nonempty UTF-8 string of at most 256 bytes without control characters. The input limit is 1 MiB, 4,096 bytes per record and 10,000 data rows after the version row.

| Record | Fields after the record letter, in order |
| --- | --- |
| V, version 1 | version, recorded P&L |
| V, versions 2 and 3 | version, recorded P&L, uppercase three-letter currency, period start inclusive, period end exclusive |
| P, all versions | instrument, strategy, signal, signed opening shares, opening mark, closing mark |
| T, version 1 | instrument, strategy, signal, fill ID, signed shares, fill price, decision/reference price, signed fee |
| T, version 2 | version 1 trade fields followed by decision time, arrival time, fill time |
| T, version 3 | version 2 trade fields followed by parent ID |
| Q, versions 2 and 3 | instrument, quote ID, observation time, price, source |
| O, version 3 | parent ID, instrument, strategy, signal, side (`buy` or `sell`), intended absolute shares, decision price, decision time, evaluation horizon |

An evaluation horizon is an absolute timestamp. It must be at or after the decision and may extend beyond the reporting period. A fill must fall in the reporting period, at or after arrival and no later than its parent's horizon. Decision ≤ arrival ≤ fill. Intended shares must be positive. Each fill belongs to exactly one parent and must match its instrument, strategy, signal, side, decision price and decision time. Filled shares cannot exceed intended shares. Fill, quote and parent IDs are each unique within their own record type. A parent may have zero fills. Every fill still needs a matching position. Capture accepts the records after the header in any order and saves them in canonical order. [Price, position and fill rules](docs/execution.md)

## Cost signs and coverage

Let the side sign be +1 for a buy and −1 for a sell. Filled and remaining share counts below are absolute. A positive cost means worse execution or a missed favorable move. A negative cost means an improvement. All amounts below exclude fees.

- **Filled execution cost** = sum of side sign × filled shares × (fill price − parent decision price) across the parent's fills.
- **Unfilled opportunity cost** = side sign × remaining shares × (eligible horizon price − parent decision price).
- **Total shortfall** = filled cost + opportunity cost. A fully filled order has zero opportunity cost, including when there is no quote at the horizon.

For the unfilled quantity, select the latest quote for the instrument between decision and horizon, both inclusive. At a tied timestamp select the greatest quote ID in UTF-8 byte order. A quote exactly 100 ms old is usable. An older quote is stale. If there is no eligible observation the price is missing. In either case the unfilled cost and total shortfall are unavailable (`null`), and the remaining quantity is reported. The observed opportunity-cost subtotal covers only orders with prices. The portfolio total is unavailable when any remaining shares lack a usable price.

Filled execution cost has the opposite sign from the existing gross execution P&L. Fees enter the booked calculation once. Neither shortfall component nor post-fill markouts enter recorded P&L, explained P&L or the residual.

## Result fields

The result keeps all version 2 reconciliation and quote fields. Each fill adds its parent ID in `parent_id`. The `orders` array is sorted by parent ID. Each order reports its ID and position key, side, intended, filled and remaining shares, decision price and time, horizon and selected quote, plus `filled_cost`, `opportunity_cost` and `total_cost`.

The horizon evidence has a `status` of `ok`, `missing`, `stale` or `not_required`. When present, the selected quote includes its ID, source, time and price. A stale observation remains visible for inspection. A fully filled order needs no observation.

At the top level, `implementation_shortfall` reports the sum of filled costs, `covered_opportunity_cost`, and `total_cost`. It also reports intended, filled and remaining shares, and breaks the remaining shares into covered, missing and stale quantities. Monetary results must fit in signed 64-bit integers. Read JSON amounts as exact integers, including when they exceed the exact range of JavaScript numbers.

## Generate and check your own ledger

From a clean checkout, run this command with Python 3. Choose a new output name for each run. The generator writes only the input you request.

```sh
python3 examples/synthetic.py build/buy.tsv --intended 100 --filled 60
```

The buy decides at 1,000 cents, fills 60 shares at 1,003, and has an eligible quote of 1,008 cents at its horizon. Filled cost is 60 × 3 = **180 cents**. The remaining 40 shares cost 40 × 8 = **320 cents** in missed opportunity. Total shortfall is **500 cents**. Separately, the closing mark is 1,010 and the fee is 6 cents. The books and the explanation both give 60 × (1,010 − 1,003) − 6 = **414 cents**.

To build an independent example, choose a side, intended quantity and decision price first. Generate fills that fit the quantity and time constraints, then generate timestamped prices without inspecting the calculator's answer. Derive recorded P&L from closing inventory value plus fill cash flows minus opening inventory value and fees. Compute both costs from the formulas above on paper or with integer arithmetic. Compare those amounts with the captured result. Try `--side sell`, `--filled 0`, or `--filled 100`. Move the horizon observation beyond the horizon, or remove it, to see how quote coverage changes. If an older quote remains eligible by time it can be reported as stale.

Capture and replay with the same executable. Capture prints the ID to use in the second command. The snapshot ID still binds the canonical input, executable checksum and exact result bytes for all three ledger versions.

```sh
escript pnltrace capture --input build/buy.tsv --kernel build/pnltrace-kernel --store snapshots
escript pnltrace replay SNAPSHOT_ID --kernel build/pnltrace-kernel --store snapshots
```

On Windows with a Visual Studio Release build, select `build/Release/pnltrace-kernel.exe`. Keep the executable originally used for each older snapshot. [Build instructions](README.md#build-and-run)

The [replay measurements](docs/replay-performance.md) cover complete and mixed quote coverage at both workload sizes.
