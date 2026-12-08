# Exchange Lab

The PnLTrace adapter takes a synthetic JSON interchange that supplies an accounting period, recorded P&L, opening positions, fills and timestamped single-price quote observations. Exchange Lab's native book produces fill events and order-book snapshots. The book example maps those records into the interchange. [Native book guide](exchange-lab-book.md)

## Run the adapter

Follow the [native book example](exchange-lab-book.md) to generate an interchange file on your machine. Pass that file to the adapter and capture its output. You can also generate a standalone synthetic ledger directly from the [public schema](../text-context.md).

The adapter multiplies each integer tick count by the instrument's declared tick size in cents. For example, BETA has a tick size of USD 0.05, so 2,002 ticks become 10,010 cents. A buy contributes positive shares and a sell contributes negative shares. Fees and recorded P&L are decimal strings in the same currency. The adapter parses them as exact cents and retains negative fees as rebates. Times are UTC Unix milliseconds. Instrument prices, fees and recorded P&L share one two-decimal currency throughout the file.

The example in the screenshot has a five-share buy and two partial fills for a five-share sell order. It records 637 cents and explains 630 cents. The 7-cent difference remains in the residual. Gross execution is 20 cents, split into −10 decision to arrival, −10 arrival to fill, and +40 unattributed. The buy uses the greater quote ID at the tied arrival timestamp. The sell has a mismatched decision quote and a stale arrival quote.

Raise the ALFA arrival quote `a-arr-z` by 10 cents, from 10,002 to 10,012 one-cent ticks, then convert the export and capture it into the same store. For the five-share buy, decision-to-arrival P&L falls 50 cents to −60 cents and arrival-to-fill P&L rises 50 cents to +40 cents. The new snapshot has a distinct ID and reconciles to the same gross execution, fees, markouts, explained P&L and residual.

![Fill a-1 shows both execution legs, the selected arrival quote, and the stale five-second markout](images/execution-trace.webp)

## Workload measurements

The published benchmark used complete and mixed quote coverage at 1,000 and 10,000 data rows. It compared the calculator with a separate integer ledger. The report lists the hardware, coverage, snapshot sizes and measured times. [Measured results](execution-benchmarks.md)
