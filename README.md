# PnLTrace

PnLTrace answers a daily reconciliation question. How much of the recorded profit or loss came from opening holdings, trade signals, execution prices and fees? Give it a TSV ledger and it returns the breakdown by instrument, strategy, signal and fill, along with any unexplained residual.

In the [sample ledger](examples/trades.tsv), opening holdings earn $10.00, the trade signal adds $5.00, and execution and fees cost $0.40. That accounts for the full $14.60 recorded profit. Capture saves the inputs and result under a snapshot ID. Replay checks that the same executable produces the same bytes.

## Open a snapshot in the local viewer

Build this checkout using the [platform instructions below](#build-and-run). Capture the bundled ledger, start the viewer, and open the loopback URL printed in your terminal. Stop the viewer with Ctrl+C.

```sh
mix escript.build
./pnltrace capture --input examples/trades.tsv --kernel ./build/pnltrace-kernel --store snapshots
./pnltrace viewer --store snapshots --kernel ./build/pnltrace-kernel
```

For a Visual Studio Release build on Windows, run these commands in PowerShell:

```powershell
mix escript.build
$kernel = (Resolve-Path .\build\Release\pnltrace-kernel.exe).Path
escript pnltrace capture --input examples/trades.tsv --kernel "$kernel" --store snapshots
escript pnltrace viewer --store snapshots --kernel "$kernel"
```

Select the ACME snapshot. Opening holdings contribute +1,000 cents ($10.00), the signal +500 cents ($5.00), gross execution -20 cents (-$0.20), and the fee -20 cents (-$0.20). Both explained and recorded profit are 1,460 cents ($14.60). The residual is zero. These dollar equivalents illustrate the example. Version 1 ledgers do not identify a currency. Select **Verify Replay** to rerun the original calculator and check its output byte for byte.

In **Overview**, read recorded and explained P&L alongside the residual. Open **Scrips** to follow an instrument down to its fills. **Compare** shows how two captures for the same period differ. [Viewer walkthrough and screenshots](docs/viewer.md)

## Try the sample with Docker

The release image for `linux/amd64` uses GitHub Container Registry. Docker Desktop users need Linux containers. After version 0.1.0 is published, pull it and show the CLI help:

```sh
docker pull --platform linux/amd64 ghcr.io/roonil03/pnltrace:0.1.0
docker run --rm --platform linux/amd64 ghcr.io/roonil03/pnltrace:0.1.0 --help
```

Capture the bundled sample into a persistent Docker volume:

```sh
docker run --rm --platform linux/amd64 -v pnltrace-snapshots-0.1.0:/snapshots ghcr.io/roonil03/pnltrace:0.1.0 capture --input /app/examples/trades.tsv --kernel /app/build/pnltrace-kernel --store /snapshots
```

The command prints a 64-character snapshot ID. Replace `SNAPSHOT_ID` below with that value and replay with the same image, so the kernel checksum matches:

```sh
docker run --rm --platform linux/amd64 -v pnltrace-snapshots-0.1.0:/snapshots ghcr.io/roonil03/pnltrace:0.1.0 replay SNAPSHOT_ID --kernel /app/build/pnltrace-kernel --store /snapshots
```

Replay prints JSON with `recorded_pnl: 1460`, `explained_pnl: 1460` and `residual: 0` (amounts are cents). The named volume persists after the container exits; keep it and the exact image for future replay.

For your own ledger, mount its directory read-only. From that directory, the following works in a POSIX shell or PowerShell (replace `trades.tsv` with your file name):

```sh
docker run --rm --platform linux/amd64 --mount "type=bind,source=${PWD},target=/input,readonly" -v pnltrace-snapshots-0.1.0:/snapshots ghcr.io/roonil03/pnltrace:0.1.0 capture --input /input/trades.tsv --kernel /app/build/pnltrace-kernel --store /snapshots
```

The image runs as UID/GID `10001:10001`. A fresh named volume is initialized with the required ownership. If you use a bind mount for snapshots instead, its directory must be writable by that user and protected from other users' writes, as described under [Snapshot format and audit boundary](#snapshot-format-and-audit-boundary).

When upgrading from the earlier root-running image, preserve the existing `pnltrace-snapshots` volume and the exact original image (image ID or immutable digest) for replay. Existing volumes retain their ownership; replacing the image does not make a populated root-owned store writable by UID `10001`. Use a new, unused named volume for new captures, as the version-specific `pnltrace-snapshots-0.1.0` examples above do. If that volume already exists with root-owned data, choose another unused name consistently in all commands. Replay older snapshots by substituting their preserved original image and original volume into the replay command; leave that store and its permissions unchanged.

To build locally from the repository root:

```sh
docker build --platform linux/amd64 -t pnltrace:local .
docker run --rm --platform linux/amd64 pnltrace:local --help
```

Use `pnltrace:local` in place of the GHCR image in the commands above. The build runs the C++ tests, Elixir formatting and compilation checks, the full Elixir suite, and a CLI capture/replay round trip. The final runtime stage copies only the CLI, kernel and sample from the build, and verifies sample capture/replay again as its default user. The compiler, CMake, Python, sources and tests stay in the build stage.

## Build and run

Requires CMake 3.16+, a C++17 compiler, Elixir matching the Mix constraint `~> 1.14` (1.14 or later within 1.x), and a compatible Erlang/OTP release. CI tests Elixir 1.18 with OTP 27 on Ubuntu and Windows. Windows also requires Windows PowerShell (`powershell.exe`) for kernel output capture. Run from the repository root:

```sh
cmake -S kernel -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --config Release
cmake -E chdir build ctest -C Release --output-on-failure
mix escript.build
./pnltrace capture --input examples/trades.tsv --kernel ./build/pnltrace-kernel --store snapshots
```

Capture prints a 64-character snapshot ID. On Windows, select the generated `pnltrace-kernel.exe` path (multi-configuration generators can put it under `build/Release/`) and invoke the CLI with `escript pnltrace ...`.

The Windows bridge compiles in memory using per-run private scratch under the account's protected `LOCALAPPDATA`, independent of inherited `TEMP`/`TMP` and the snapshot store. It validates the compiler directory's owner, ACL and ancestry before compilation and cleans scratch on exit. A redirected `LOCALAPPDATA` with replaceable ancestry is rejected. This includes some packaged application sandboxes; use the account's ordinary protected local application directory when invoking the CLI there.

Windows paths support CJK and accented names. Some Erlang/OTP releases, including OTP 27, [truncate supplementary Unicode characters during filename conversion](https://github.com/erlang/otp/blob/OTP-27.3/erts/emulator/beam/erl_unicode.c), so names containing characters such as 😀 can resolve to a different file. PnLTrace checks the runtime's conversion and rejects affected input, executable, snapshot-store and temporary-directory paths before accessing them. On affected runtimes, use names without supplementary characters. The C++ kernel invoked directly supports native Windows Unicode paths, including those characters.

Windows native staging helpers compile only in private scratch under an existing protected `LOCALAPPDATA`, independent of `TEMP` and `TMP`. Managed ownership, DACL and reparse checks establish safe ancestry before compilation; configurations allowing another ordinary account to replace ancestors or mutate that root fail closed. Compiler intermediates contain the fixed helper source, and cleanup completes before the staging call returns. No existing directory permissions are changed.

Capture and replay allow 30 seconds for the kernel calculation by default. For a larger ledger, pass `--timeout-ms 120000` to allow two minutes.

On Unix, `mix compile` builds a small POSIX supervisor with CMake and the C++17 compiler and embeds it in the application and escript. Build the escript on the OS and architecture where it will run; the installed CLI does not require CMake or a compiler. Each invocation briefly materializes the embedded helper in a private directory, then unlinks it before starting the kernel. The default executable temporary root is `/tmp` (`/private/tmp` on macOS). To use another executable filesystem, set `PNLTRACE_SUPERVISOR_TMPDIR`. Every directory in that path must be owned by the caller or root, must not be a symlink, and must disallow group/other writes unless sticky. An unsafe root is rejected before kernel launch. This setting is independent of `TMPDIR` and snapshot storage.

The Unix supervisor waits for the direct kernel's exit status and stdout EOF. Wrappers may exit before their workers finish writing; the deadline and byte budget still apply. Before returning, it terminates any remaining processes in the owned process group, including workers that closed stdout. EOF from a cancelled caller also stops that group.

Kernel stdout is limited to 16 MiB (16,777,216 bytes) by default. Pass `--max-output-bytes N` to configure a positive byte budget up to 2,147,483,647. Output exactly at the limit succeeds unchanged; exceeding it terminates the kernel process tree and reports the limit. Capture and replay remove their temporary stages after a limit error. Windows transports stdout and timeout status through inherited pipes without output or timeout files in the shared store. The Elixir `capture!`, `replay!`, and `Pnltrace.Kernel.run!` functions accept the byte budget as an optional argument after the timeout.

```sh
./pnltrace replay SNAPSHOT_ID --kernel ./build/pnltrace-kernel --store snapshots
```

Replay bounds metadata to 16 KiB (16,384 bytes), saved ledger input to 1 MiB (1,048,576 bytes), and saved results to the configured `--max-output-bytes` budget. It counts bytes while reading, checks the requested snapshot identity before reading ledger/results, and verifies both data checksums in chunks before normalizing or parsing the retained bytes. Version 1 snapshot IDs and metadata remain compatible.

Replay prints the saved JSON result after checking the snapshot and rerunning the exact kernel. A changed executable, modified input/result, unsupported snapshot version, or different recalculated result produces an error and a nonzero exit status. Keep the exact executable from the original release available: recompiling identical source can produce a different binary checksum. The executable is always supplied by the caller; snapshots contain data only and cannot select an executable.

## Input contract

Version 2 adds a reporting period, currency, timestamped fills and source quotes. Capture the bundled Exchange Lab sample and open fill `a-1` to follow a five-share buy from its decision quote through its later prices. [Input format and quote rules](docs/execution.md) · [Sample and fill screenshot](docs/exchange-lab.md) · [Measured results](docs/execution-benchmarks.md)

### Version 1

Input is UTF-8 TSV, version 1, with no column-name row. The first row must be a `V` record containing the version and recorded P&L. Zero or more `P` position records and `T` trade records may follow; a ledger containing only the `V` record is valid. The CLI accepts interleaved position and trade records and canonicalizes them into positions followed by trades. When invoking the kernel directly, positions must precede trades; see the [kernel input contract](kernel/README.md#input-version-1). The labels below describe columns and are not additional rows:

```text
V<TAB>1<TAB>recorded_pnl
P<TAB>instrument<TAB>strategy<TAB>signal<TAB>opening_signed_quantity<TAB>opening_mark<TAB>closing_mark
T<TAB>instrument<TAB>strategy<TAB>signal<TAB>fill_id<TAB>signed_quantity<TAB>fill_price<TAB>reference_price<TAB>fee
```

All amounts are signed 64-bit integer cents; quantities are integer shares. Optional leading `+` or `-` signs are accepted. Prices and marks must be nonnegative; signed fees support negative rebates. Positive quantities are long positions/buys and negative quantities are short positions/sells. Fills must have nonzero quantities. IDs are nonempty valid UTF-8 without control characters; spaces, Unicode, quotes and backslashes are supported. Position keys `(instrument, strategy, signal)` and fill IDs are unique. All positions for one instrument must use the same opening and closing marks across strategies and signals. Each trade must match a position key; include a zero opening position for a signal that starts trading during the period. Its opening mark is still required. Recorded P&L is the externally observed amount for the same period and scope, including costs. A missing version row, blank internal lines, malformed integers, unknown versions and unmatched trades are rejected. The CLI accepts LF or CRLF and normalizes integer spellings, record ordering and final newline.

Opening and closing marks are carried by `P` records; fill reference prices and costs are carried by `T` records. This single ledger is the ingest surface: convert upstream exports into this explicit format before capture. All marks and prices must use the same currency/unit convention. Currency conversion, corporate actions, fractional shares and automatic market-data retrieval are outside version 1.

Both the CLI and standalone kernel enforce a 1,048,576-byte input limit (including terminators), a 4,096-byte record limit (excluding LF or CRLF), at most 10,000 data rows after the header, and at most 256 UTF-8 bytes per identifier. Capture reads fixed-size chunks, validates the header before subsequent records, and rejects extra fields without splitting the rest of the row. Signs and leading zeros remain accepted within these limits; signed 64-bit magnitude is checked before arbitrary-precision conversion. Canonical input must also fit the input-byte limit: if adding the final LF grows a near-limit ledger beyond it, capture rejects it. The standalone kernel does not add an input terminator.

## Explanation

For each position and fill:

- Position P&L = opening signed quantity × (closing mark − opening mark).
- Signal P&L = fill signed quantity × (closing mark − reference price).
- Execution P&L = fill signed quantity × (reference price − fill price).
- Net execution P&L = execution P&L − fees.
- Explained P&L = position P&L + signal P&L + net execution P&L.

For the whole ledger, total explained P&L is the sum of position explained P&L, and residual = recorded P&L − total explained P&L. Recorded P&L and residual are top-level values.

The output includes `calculation_version`, `recorded_pnl`, `explained_pnl`, `residual`, `components`, and position, signal and fill detail arrays. The decomposition is an accounting identity under the supplied reference prices, not a causal estimate of a strategy's performance. A residual identifies an amount outside the supplied explanation and should be investigated, not silently allocated.

The kernel emits JSON Unicode escapes for all characters with the Unicode [Bidi_Control property](https://www.unicode.org/Public/UCD/latest/ucd/PropList.txt). Decoding recovers the original identifier; ordinary right-to-left letters retain their UTF-8 spelling. Existing snapshots remain replayable with their original executable and saved bytes. Applications that decode identifiers for display must handle bidirectional formatting in their own display layer.

The sample holds 10 shares from 10000 to 10100 cents and buys 5 shares at 10004 against a 10000 reference, with a 20-cent fee. It explains 1000 cents of position P&L, 500 cents of signal P&L and −40 cents of net execution P&L. Recorded and explained P&L are both 1460 cents, so residual is zero.

## Snapshot format and audit boundary

Each `snapshots/<id>/` contains:

- `input.tsv`: canonical ledger with sorted positions and trades, followed by sorted source quotes for version 2.
- `result.json`: the exact successful kernel stdout.
- `metadata.json`: snapshot version, identity, UTC capture time, calculation version, and SHA-256 hashes of canonical input, result and selected executable.

Snapshot identity is SHA-256 of `pnltrace-snapshot-v1\n`, the lowercase input hash, newline, executable hash, newline, result hash and newline. Capture writes into a temporary directory and publishes with a same-filesystem rename only after successful validation. Repeated capture with identical input, executable and result reuses the original verified snapshot and capture timestamp. Existing snapshots are never overwritten by the application. A failed capture removes its temporary directory while its parent remains protected. Capture rejects stores and ancestry that another ordinary account can mutate, instead of using such paths for writes or recursive cleanup. On Unix, directories must be owned by the caller or root and exclude group/other write access; root-owned sticky temporary ancestors are supported. Newly created stages are checked before financial writes; an unsafe empty stage is removed without traversing its contents. On Windows, a native guardian holds directory handles that prevent ancestor renames, verifies ownership and DACLs, and rejects reparse points and remote/removable volumes. Every new Windows capture/replay stage has a protected current-user-only DACL from creation, including inheritance to its files. Existing directory permissions are never tightened automatically. Use a store protected against writes by other accounts (read sharing is supported); newly captured Windows snapshots remain private. Preserve the whole snapshot directory when copying it.

Capture and replay bind results to recorded P&L, position and fill identities, quantities, marks, reference prices and signed fees in the canonical input. They reconcile component arithmetic, closing quantities, fill-to-position totals, position-to-signal totals and overall totals. Pricing calculations remain in the C++ kernel. Replay also checks canonical input, all content hashes, metadata version/identity, calculation version, executable checksum and byte-for-byte output equality. Checksums detect corruption and ordinary edits; they are not signatures and do not authenticate an archive against an attacker who can rewrite its data and hashes. Treat the caller-selected executable and processes running as the same account as trusted, and protect snapshot storage with ordinary filesystem access controls. Windows replay stages its verified input and kernel output under ACL-verified `LOCALAPPDATA`, independent of a shared `TEMP`; each replay directory is created with a protected, current-user-only DACL before any financial bytes are written. If a safe local root cannot be established, replay fails before staging data. Unix replay directories use mode `0700`. A lost native guardian leaves its staging directory in place rather than attempting cleanup without protection. Do not modify a selected executable while capture/replay is running.

## Validation

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test --exclude integration
PNLTRACE_KERNEL="$PWD/build/pnltrace-kernel" mix test
```

For a Visual Studio Release build on Windows, run the full suite from PowerShell:

```powershell
$env:PNLTRACE_KERNEL = (Resolve-Path .\build\Release\pnltrace-kernel.exe).Path
mix test
```

For a single-configuration Windows build, use the generated `.exe` path instead.

The integration tests require the actual compiled kernel and test capture, repeated capture, exact replay, expected accounting results, tampered results and rejected executable substitution. GitHub Actions builds and tests C++, runs the complete Elixir suite, builds the escript, and exercises capture/replay through the CLI.
