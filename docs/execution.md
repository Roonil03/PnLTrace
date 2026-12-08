# Trace a fill to its reference quotes

A version 2 ledger records when the trading decision, order arrival and fill happened. A quote is one observed reference price with a source and an ID. All prices and P&L use integer hundredths of the named currency. The tool does no currency conversion.

## Records

Separate fields with one tab. The header comes first. The remaining records may arrive in any order. Capture writes positions, fills and quotes in canonical order before hashing them. The v1 validation rules for identifiers, signed integers, prices, position keys and fills also apply here.

| Row | Fields in order |
| --- | --- |
| `V` | `2`, recorded P&L, currency, reporting start, reporting end |
| `P` | instrument, strategy, signal, opening shares, opening mark, closing mark |
| `T` | instrument, strategy, signal, fill ID, signed shares, fill price, declared decision price, signed fee, decision time, arrival time, fill time |
| `Q` | instrument, quote ID, quote time, price, source |

Times are nonnegative Unix milliseconds in UTC. The reporting interval includes its start and excludes its end. A fill must be inside that interval. Decision time ≤ arrival time ≤ fill time. There must be room for another 5,000 milliseconds after the fill in a signed 64-bit integer. Quotes can precede or follow the reporting interval, so earlier decisions and late markouts remain observable. Currency is a three-letter uppercase code. Quote IDs are unique across the ledger. The 1 MiB input, 4,096-byte record, 256-byte identifier and 10,000-data-row limits include the new records. The header does not count as a data row.

## Select a quote

For a decision or arrival, use the latest quote for that instrument whose timestamp is at or before the event. For a markout, look at the fill time plus **100 ms**, **1 second** or **5 seconds**. The quote must be strictly after the fill and no later than the target. When timestamps tie, the greatest quote ID in UTF-8 byte order wins. The source identifies the selected observation.

The maximum quote age is 100 ms, including the boundary. Age is the target time minus the selected quote time. A quote that is too old is **stale**. If there is no eligible quote, the status is **missing**. A fresh decision quote that disagrees with the fill’s declared reference is a **mismatch**. These statuses preserve the difference between a measured zero and an unknown amount.

## Reconcile the fill

For a five-share buy, suppose the decision quote is 10,000 cents, the arrival quote is 10,002 and the fill costs 10,004. Decision to arrival is 5 × (10,000 − 10,002) = −10 cents. Arrival to fill is 5 × (10,002 − 10,004) = −10 cents. Together they explain the −20 cents of gross execution. Raising the arrival quote by ten cents changes the legs to −60 and +40. Their sum stays −20. A sell uses its negative share quantity in both formulas.

When either reference check fails, both measured legs are unavailable. The entire signed gross execution contribution goes into **unattributed execution**. Across fills, the two measured legs plus unattributed execution equal gross execution. Subtract the signed fees to get net execution. A rebate is a negative fee. The residual still equals recorded P&L minus explained P&L.

A **markout** measures how the price moved after execution. Multiply signed shares by (later quote price − fill price). A later quote at 10,007 cents gives this buy a +15-cent markout. A markout has no effect on the reconciliation. Each horizon reports P&L on covered shares and counts the covered, missing and stale shares separately, using absolute quantities. A sum of zero with zero covered shares means there were no observations.

## Inspect and replay

Capture a v2 file with the same `capture` command as a v1 file. In **Overview**, inspect execution costs and the coverage at each horizon. Under **Fills**, open a fill to read its signed quantity, execution time, declared reference, selected quote IDs, sources, timestamps and prices. Compare the event and quote times to see why a quote was accepted or marked stale. To try another source quote, capture the revised input separately. Two v2 captures must cover the same reporting interval for a same-period comparison.

The snapshot still contains `input.tsv`, `metadata.json` and `result.json`. The snapshot format remains version 1. The calculation version for these ledgers is 2. Replay still requires the caller to supply the matching executable and checks the output byte for byte. Keep the original executable to replay an older snapshot. [Build, capture and replay](../README.md)

The walkthrough shows the five-share buy above. [Fill screenshot and adapter instructions](exchange-lab.md) · [Measured coverage and runtime](execution-benchmarks.md)

Version 3 adds parent orders and separately values unfilled shares. [Order schema and formulas](../text-context.md)
