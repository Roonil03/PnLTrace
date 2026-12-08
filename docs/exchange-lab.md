# Exchange Lab

The PnLTrace adapter takes a synthetic JSON interchange that supplies an accounting period, recorded P&L, opening positions, fills and timestamped single-price quote observations. Exchange Lab's native book produces fill events and order-book snapshots. The book example maps those records into the interchange. [Native book guide](exchange-lab-book.md)

## Run the compact sample

Build the Release kernel and escript using the [repository build instructions](../README.md#build-and-run). With Python 3 available, convert the source export and capture it.

```sh
python3 examples/exchange_lab/adapter.py examples/exchange_lab/sample.json build/exchange-lab.tsv
escript pnltrace capture --input build/exchange-lab.tsv --kernel build/pnltrace-kernel --store snapshots
```

On Windows, use `python` or `py -3` and select the built kernel at `build/Release/pnltrace-kernel.exe` for a Visual Studio build. The ready-to-capture [TSV sample](../examples/exchange_lab/sample.tsv) is also checked in.

The adapter multiplies each integer tick count by the instrument's declared tick size in cents. For example, BETA has a tick size of USD 0.05, so 2,002 ticks become 10,010 cents. A buy contributes positive shares and a sell contributes negative shares. Fees and recorded P&L are decimal strings in the same currency. The adapter parses them as exact cents and retains negative fees as rebates. Times are UTC Unix milliseconds. Instrument prices, fees and recorded P&L share one two-decimal currency throughout the file.

The [sample export](../examples/exchange_lab/sample.json) has a five-share buy and two partial fills for a five-share sell order. It records 637 cents and explains 630 cents. The 7-cent difference remains in the residual. Gross execution is 20 cents, split into −10 decision to arrival, −10 arrival to fill, and +40 unattributed. The buy uses the greater quote ID at the tied arrival timestamp. The sell has a mismatched decision quote and a stale arrival quote.

Raise the ALFA arrival quote `a-arr-z` by 10 cents, from 10,002 to 10,012 one-cent ticks, then convert the export and capture it into the same store. For the five-share buy, decision-to-arrival P&L falls 50 cents to −60 cents and arrival-to-fill P&L rises 50 cents to +40 cents. The new snapshot has a distinct ID and reconciles to the same gross execution, fees, markouts, explained P&L and residual.

![Fill a-1 shows both execution legs, the selected arrival quote, and the stale five-second markout](images/execution-trace.webp)

## Run the exact benchmark

On Linux, install GNU `time` to collect the kernel's peak resident set size. On macOS the runner uses the system `time`, and on Windows it reads the kernel's peak working set.

```sh
python3 -B -m unittest discover -s test -p execution_benchmark_test.py
python3 -B tools/execution_benchmark.py --kernel build/pnltrace-kernel --cli pnltrace --repeats 10
```

The optional Docker target includes the Release build and GNU `time`.

```sh
docker build --target benchmark -t pnltrace-benchmark .
docker run --rm pnltrace-benchmark
```

Use `--sample-only` with the standalone script to run the compact capture and replay check without the timed workloads.

The runner produces one JSON report. It generates four workloads, using complete and mixed quote coverage at both 1,000 and 10,000 data rows. Each ten-row group contains one position, two partial fills, and seven quotes. Mixed coverage includes missing and stale observations, a decision-price mismatch, timestamp ties, an observation exactly at fill, and observations beyond the lookup horizon. The suites exercise buy and sell signs, one- and five-cent tick sizes, and rebates.

The generator derives recorded P&L from opening inventory, signed fill cash flows, fees, and closing inventory. The complete workloads have zero residual. The mixed workloads add a deliberate 7-cent difference to recorded P&L.

The integer oracle evaluates the source export separately from TSV conversion. It scans each instrument's observations, compares every result field, and checks exact output bytes across repeated kernel runs, capture, and replay. Each timed capture uses a fresh store. The runner also captures and replays both versions of the five-share arrival example and checks their distinct snapshot IDs.

Elapsed times include process startup and report the median and nearest-rank 95th percentile in milliseconds. The memory measurement comes from a separate standalone kernel launch. Snapshot size is the sum of the canonical input, result, and metadata file sizes. Coverage uses absolute shares, with missing and stale quantities reported per horizon. [Measured benchmark results](execution-benchmarks.md)