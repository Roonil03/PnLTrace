# Deterministic daily equity attribution kernel

Input is bounded to 1,048,576 bytes including terminators, 4,096 bytes per record excluding LF/CRLF, 10,000 data rows after the header, and 256 UTF-8 bytes per identifier. Records are read incrementally; excess fields are rejected before their strings are allocated. These limits match the CLI; see the root README for canonicalization at the byte limit.

Build with a C++17 compiler and CMake 3.16 or later:

```sh
cmake -S kernel -B kernel/build -DCMAKE_BUILD_TYPE=Release
cmake --build kernel/build --config Release
kernel/build/pnltrace-kernel input.tsv
```

For Visual Studio builds, the executable is under `kernel/build/Release/`.
The executable accepts exactly one input file path. It writes a single compact
JSON object and newline to stdout on success. Errors go to stderr with no partial
JSON; invalid input returns 1, and incorrect argument count returns 2.

## Input version 1

Headerless UTF-8 TSV; LF and CRLF line endings are accepted. The final newline is
optional. Empty rows, BOMs, extra columns, and whitespace in numeric fields are
rejected. Identifiers must be nonempty valid UTF-8 without control characters.
All numeric fields are signed 64-bit base-10 integers, optionally prefixed by `+`
or `-`. Prices and P&L are cents; quantities are integral shares. Negative fees
represent rebates. No floating point or implicit rounding is used.
Opening/closing marks, fill prices and reference prices must be nonnegative;
fills must have nonzero quantities. All positions for one instrument must use
the same opening and closing marks, including positions under different
strategies or signals.

```text
V<TAB>1<TAB>recorded_pnl
P<TAB>instrument<TAB>strategy<TAB>signal<TAB>opening_signed_quantity<TAB>opening_mark<TAB>closing_mark
T<TAB>instrument<TAB>strategy<TAB>signal<TAB>fill_id<TAB>signed_quantity<TAB>fill_price<TAB>reference_price<TAB>fee
```

The version row must come first, followed by zero or more positions, then zero or
more fills. A position key is `(instrument, strategy, signal)` and must be unique.
Every fill requires a matching position, including a position with zero opening
quantity for a new trade. Fill IDs are globally unique within the input file.
Buying is positive quantity and selling is negative. Input marks are used as
supplied; the caller provides a consistent daily closing mark and reference-price
policy. This model handles daily equity cash P&L, without corporate actions,
funding, FX conversion, or intraday mark histories.

For each position and its fills:

```text
position_pnl = opening_quantity * (closing_mark - opening_mark)
signal_pnl = sum(fill_quantity * (closing_mark - reference_price))
execution_pnl = sum(fill_quantity * (reference_price - fill_price))
fees = sum(fee)
net_execution_pnl = execution_pnl - fees
explained_pnl = position_pnl + signal_pnl + net_execution_pnl
closing_quantity = opening_quantity + sum(fill_quantity)
```

Across the full ledger, `explained_pnl` is the sum of position explained P&L.
The global residual is `recorded_pnl - explained_pnl`; recorded P&L and residual
are top-level values.

`execution_pnl` is signed improvement relative to the reference; worse execution
is negative. `fees` is a signed cost and is subtracted. Thus reference prices
split total trade economics between signal and execution without changing total
explained P&L. Residuals are retained exactly, including nonzero residuals.

## JSON version 1

Top-level fields: `calculation_version` (string `"1"`), `recorded_pnl`,
`explained_pnl`, `residual`, `components`, `positions`, `signals`, and `fills`.
Every component group has `position_pnl`, `signal_pnl`, `execution_pnl`, `fees`,
`net_execution_pnl`, and `explained_pnl`. Position rows also include their key,
opening/closing quantities and marks. Signal rows aggregate across instruments
by `(strategy, signal)`. Fill rows include their key, ID, quantity and prices;
their `position_pnl` is zero.

Positions are sorted by `(instrument, strategy, signal)`; signals by
`(strategy, signal)`; fills by `(instrument, strategy, signal, fill_id)`. Strings
use case-sensitive bytewise lexicographical ordering. Object fields have a fixed
order and numbers use the classic locale. Reordering input rows within their
position and fill sections produces byte-identical JSON.

All arithmetic operations, including intermediate differences, products,
canonical-order running totals, net values and residual, are checked for signed
64-bit overflow. An overflow is rejected even when later values could offset it.
Consumers using JavaScript should parse integers losslessly (for example with
Python integers or a lossless JSON parser) if values exceed `2^53 - 1`.


## Input version 2

Version 2 keeps the position shape and extends the header and fill records with
the reporting period and execution timestamps. Quote records supply one
observed price per instrument, timestamp and source.

```text
V<TAB>2<TAB>recorded_pnl<TAB>currency<TAB>start_ms<TAB>end_ms
P<TAB>instrument<TAB>strategy<TAB>signal<TAB>opening_signed_quantity<TAB>opening_mark<TAB>closing_mark
T<TAB>instrument<TAB>strategy<TAB>signal<TAB>fill_id<TAB>signed_quantity<TAB>fill_price<TAB>reference_price<TAB>fee<TAB>decision_ms<TAB>arrival_ms<TAB>fill_ms
Q<TAB>instrument<TAB>quote_id<TAB>time_ms<TAB>price<TAB>source
```

Currency is exactly three uppercase ASCII letters. Monetary values have two
fractional decimal places and are stored as integral cents. Timestamps are
nonnegative UTC Unix milliseconds in the signed 64-bit range. The period is
half-open and must have positive length. Each fill must fall in the period,
leave room for 5,000 ms after its timestamp, and have decision and arrival
timestamps in nondecreasing order up to the fill. Quotes and the decision and
arrival timestamps may precede the start. Quotes may follow the end.

The header comes first. Positions, fills and quotes can be interleaved after it.
A matching position is still required for each fill. Quote prices must be
nonnegative. Instruments, quote IDs and sources use the same identifier rules
as the other records. Quote IDs are unique across the file's quote records.
The record and input limits count quotes.

## JSON version 2

The output keeps every version 1 P&L field and uses calculation version "2".
The top level adds the currency and reporting period. Each fill includes its
three timestamps, quote evidence for decision and arrival, both execution legs,
unattributed execution, and markouts at 100, 1,000 and 5,000 ms.

For each target timestamp, the kernel finds the instrument's latest quote at
or before the target. The highest bytewise quote ID wins timestamp ties. A
quote up to 100 ms older than the target is fresh. A fresh decision quote must
also match the fill's declared reference price.

```text
decision_to_arrival_pnl = quantity * (decision_quote_price - arrival_quote_price)
arrival_to_fill_pnl = quantity * (arrival_quote_price - fill_price)
markout_pnl = quantity * (markout_quote_price - fill_price)
```

The split legs are available when both decision and arrival quotes are usable.
Otherwise both legs are null and the fill's existing execution P&L is reported
in unattributed execution. The kernel retains evidence for stale quotes and
decision mismatches and reports null evidence for missing quotes.

A markout only considers quotes strictly after the fill and at or before the
horizon. Its P&L is null for stale or missing quotes. Markouts are independent of
execution attribution. The legacy components still determine explained P&L and residual. The top
level reports execution totals and the covered and uncovered quantities, and
for each horizon it reports the sum of observed markouts and the covered,
missing and stale quantities. Quantity totals count absolute shares and are
checked for signed 64-bit overflow.

## Version 3

See the [parent-order schema and shortfall formulas](../text-context.md). Version 3 preserves the position, signal, execution, fee and residual calculation. Orders appear as separate diagnostics in the JSON result.
