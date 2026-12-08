# Execution attribution benchmarks

The benchmark checked four synthetic v2 ledgers with 1,000 or 10,000 data rows. All 40 timed capture and replay pairs matched the standalone kernel byte for byte. The independent oracle matched every decoded result field. Complete ledgers reconciled to zero residual, and mixed ledgers retained the deliberate 7-cent residual.

## Environment and method

The Release build ran in Docker Desktop on Linux amd64 under WSL2, on an Intel Core i9-11900H. The Docker VM exposed 16 logical CPUs and 8,182,960,128 bytes of memory. The image used Debian 12.15, GCC 12.2, Elixir 1.18.6, Erlang/OTP 27 and Python 3.11.2.

Each case ran 10 times sequentially. The timer includes process startup. Capture used a fresh store for every repeat, and replay used the snapshot from that repeat. p50 is the median and p95 is nearest rank, which is the largest of 10 samples. These measurements describe this run on a shared development VM. More repetitions and an isolated host would give a more stable tail estimate.

Each ten-row group contains one position, two partial fills and seven quotes. The generator derives recorded P&L from opening inventory, signed fill cash flows, fees and closing inventory. The oracle evaluates the source records independently of TSV conversion and scans the instrument's quotes for each target. It checks the split, fees, recorded and explained P&L, residual, quote selections, markouts and coverage at both the fill and ledger levels. Mixed observations include stale and missing quotes, a decision-price mismatch, equal-time quote IDs, a quote exactly at fill, and quotes after a target.

## Runtime

Times are milliseconds. Each cell shows p50 / p95.

| Data rows | Coverage | Standalone kernel | Capture CLI | Replay CLI |
| ---: | --- | ---: | ---: | ---: |
| 1,000 | Complete | 7.219 / 9.081 | 719.289 / 1,473.500 | 944.540 / 2,199.595 |
| 1,000 | Mixed | 6.547 / 16.030 | 775.744 / 1,443.242 | 975.911 / 1,568.403 |
| 10,000 | Complete | 53.360 / 531.013 | 2,511.135 / 3,632.313 | 5,045.070 / 13,334.124 |
| 10,000 | Mixed | 45.373 / 108.016 | 2,127.535 / 3,234.894 | 4,270.247 / 7,454.515 |

## Peak memory and snapshot size

Sizes are bytes. GNU `time` measured peak resident set size (RSS) in one separate invocation of each command per case. The CLI measurements include the Elixir runtime and reflect the command-level peak reported by the operating system. Measuring the combined RSS of concurrently running processes would require separate instrumentation. Snapshot size is the sum of canonical `input.tsv`, `result.json` and `metadata.json`. Metadata is 421 bytes per snapshot.

| Data rows | Coverage | Kernel peak RSS | Capture peak RSS | Replay peak RSS | Canonical input | Result JSON | Snapshot total |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | Complete | 4,382,720 | 119,320,576 | 159,707,136 | 49,593 | 226,779 | 276,793 |
| 1,000 | Mixed | 4,317,184 | 116,015,104 | 145,498,112 | 49,593 | 218,337 | 268,351 |
| 10,000 | Complete | 11,051,008 | 228,069,376 | 727,490,560 | 495,544 | 2,259,452 | 2,755,417 |
| 10,000 | Mixed | 10,698,752 | 224,509,952 | 744,947,712 | 495,544 | 2,174,966 | 2,670,931 |

## Coverage and reconciliation

Coverage counts absolute shares. Split coverage is covered / uncovered. For each markout horizon the counts are covered / missing / stale.

| Data rows | Coverage | Execution split | 100 ms | 1,000 ms | 5,000 ms |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1,000 | Complete | 500 / 0 | 500 / 0 / 0 | 500 / 0 / 0 | 500 / 0 / 0 |
| 1,000 | Mixed | 200 / 300 | 300 / 200 / 0 | 200 / 100 / 200 | 300 / 0 / 200 |
| 10,000 | Complete | 5,000 / 0 | 5,000 / 0 / 0 | 5,000 / 0 / 0 | 5,000 / 0 / 0 |
| 10,000 | Mixed | 2,000 / 3,000 | 3,000 / 2,000 / 0 | 2,000 / 1,000 / 2,000 | 3,000 / 0 / 2,000 |

Both 1,000-row ledgers explained −14,000 cents. Both 10,000-row ledgers explained −140,000 cents. The execution split summed to gross execution in every workload. Markout totals summed only observed P&L.

| Data rows | Coverage | Decision to arrival (¢) | Arrival to fill (¢) | Unattributed (¢) | Gross execution (¢) | Residual (¢) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1,000 | Complete | +2,000 | +2,600 | 0 | +4,600 | 0 |
| 1,000 | Mixed | +800 | +1,040 | +2,560 | +4,400 | +7 |
| 10,000 | Complete | +20,000 | +26,000 | 0 | +46,000 | 0 |
| 10,000 | Mixed | +8,000 | +10,400 | +25,600 | +44,000 | +7 |

The compact sample raises the selected arrival quote by 10 cents on a five-share buy. Decision-to-arrival falls 50 cents, from −10 to −60 cents, and arrival-to-fill rises 50 cents, from −10 to +40 cents. The original and revised inputs yield distinct snapshot IDs. Both snapshots replay byte for byte and agree on gross execution, fees, markouts, explained P&L and residual. [Compact sample](exchange-lab.md#run-the-compact-sample)

## Reproduce the run

```sh
docker build --target benchmark -t pnltrace-benchmark .
docker run --rm pnltrace-benchmark
```

The command emits the timed results, standalone kernel RSS, snapshot size, coverage, exact result hashes, and the five-share comparison as JSON. [Local benchmark commands](exchange-lab.md#run-the-exact-benchmark)