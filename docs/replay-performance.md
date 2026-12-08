# Snapshot replay measurements

Both 10,000-row workloads met the 30% targets for median replay time and peak memory. Every replay returned the original bytes. These results cover saved version 2 ledgers with the original calculator executable.

## Fresh CLI processes

Each cell gives the original and optimized measurements. Times are seconds. Peak memory is resident memory in MiB (1,048,576 bytes). The maximum is the largest process peak across 30 runs.

| Rows | Quotes | Median time, before → after | p95 time, before → after | Median peak MiB, before → after | Maximum peak MiB, before → after |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1,000 | Complete | 1.681 → 1.025 | 3.584 → 2.137 | 140.088 → 102.568 | 143.832 → 104.777 |
| 1,000 | Mixed | 1.015 → 0.767 | 2.588 → 5.254 | 128.414 → 102.033 | 133.387 → 105.047 |
| 10,000 | Complete | 4.053 → 1.335 | 5.538 → 1.741 | 685.002 → 147.883 | 691.500 → 150.234 |
| 10,000 | Mixed | 4.298 → 1.407 | 8.297 → 1.950 | 693.652 → 143.170 | 699.840 → 146.242 |

### The 10,000-row targets

- With complete coverage, median time fell 67.1%. Maximum peak memory fell 78.3% and the median process peak fell 78.4%.
- With mixed coverage, median time fell 67.3%. Maximum peak memory fell 79.1% and the median process peak fell 79.4%.

The 1,000-row mixed case had a slower p95 after optimization, from 2.588 to 5.254 seconds. Its median improved. The shared host had competing workloads, so these timings include scheduling delays.

## What took time

Separate instrumented processes timed individual stages. Each cell below is the median in milliseconds, before → after. Startup spans process launch to CLI entry. Reads and hashing are timed inside the bounded file reader and checksum functions. Kernel time includes staging supervisor startup, calculation and output transport. Validation checks the result against the retained ledger. Emission writes the verified result to standard output.

| Rows | Quotes | Startup | File reads | SHA-256 | Parsing | Kernel | Independent validation | Output |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1,000 | Complete | 405.2 → 469.0 | 1.0 → 1.0 | 22.8 → 31.4 | 178.0 → 49.1 | 47.8 → 42.7 | 16.3 → 6.5 | 100.9 → 47.1 |
| 1,000 | Mixed | 382.9 → 776.4 | 0.9 → 1.2 | 25.2 → 52.6 | 148.3 → 70.7 | 40.2 → 56.8 | 12.9 → 8.2 | 63.6 → 65.0 |
| 10,000 | Complete | 492.3 → 472.3 | 5.7 → 4.2 | 38.1 → 25.5 | 3,390.9 → 702.7 | 452.6 → 235.4 | 433.4 → 149.7 | 1,902.3 → 268.1 |
| 10,000 | Mixed | 480.0 → 835.4 | 4.2 → 6.2 | 33.0 → 56.3 | 3,057.8 → 1,368.2 | 327.1 → 332.6 | 337.4 → 191.2 | 1,876.5 → 356.8 |

Each stage used eight fresh runs per build and workload. The stage medians exclude some file operations, setup and process exit. They do not add up to the uninstrumented totals.

The initial profile showed repeated ledger and JSON parsing and a costly write of the full result. Replay now reuses the parsed canonical input and independently validates the saved result once. Byte equality carries that check over to the recalculated output. Strict JSON decoding scans integers and plain string spans directly. The CLI emits the verified bytes in bounded chunks.

## Packaged CLI confirmation

After integrating the version 3 validator and viewer, the CLI taken directly from the production image replayed the same four original snapshots. All 120 outputs matched. This separate run used 30 fresh processes per case on the same four logical CPUs with the same scheduler settings. The paired comparison above supplies the before-and-after percentages.

| Rows / coverage | Median seconds | p95 seconds | Maximum peak MiB |
| --- | ---: | ---: | ---: |
| 1000 / complete | 0.492 | 0.604 | 105.2 |
| 1000 / mixed | 0.438 | 0.554 | 104.3 |
| 10000 / complete | 1.087 | 1.327 | 150.9 |
| 10000 / mixed | 1.187 | 1.317 | 145.6 |

## Method and limits

The comparison ran in a Linux x86-64 Docker container on an Intel Core i9-11900H with Debian 12, Elixir 1.18.6 and Erlang/OTP 27. Both builds used the same four logical CPUs and runtime settings (`+S 2:2 +SDcpu 2 +SDio 1`). Each workload had 30 original and 30 optimized launches. The harness ran one process at a time and alternated which build ran first in each pair. Timing included process startup, stdout collection and exit. Linux `wait4` supplied the process peak in KiB. A fresh process can still benefit from the operating system’s file cache. p95 is the nearest-rank 95th percentile.

Both builds used the same four original snapshots and the same recorded executable. The input generator produced buys, sells, partial fills, rebates and tied quote timestamps. Mixed coverage included missing or stale observations. An independent integer ledger checked the original results. Every timed replay matched the saved result and standalone executable byte for byte. The rows count applies to data records after the version header. The inputs were 49,593 and 495,544 bytes, within the 1 MiB limit.

[Public generation instructions](../text-context.md) · [Coverage and ledger sizes](execution-benchmarks.md)
