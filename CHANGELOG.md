# Changelog

## Unreleased

- Added timestamped execution attribution and post-fill markouts in version 2 ledgers. The viewer links each measured value to its source quote and reports missing coverage.

- Added a local snapshot viewer with a P&L waterfall, instrument and trade details, same-period comparisons, replay verification and a reference-price preview.
- Reworked the viewer around a ruled ledger, with shared navigation, signed amounts and separate layouts for tracing fills and comparing captures.
- Added instrument totals, fill counts, gross buy and sell values, and execution improvement in basis points. The corrected ACME example shows a fee rebate and a nonzero residual.

## [0.1.0] - 2026-12-03

Initial release of PnLTrace: a command-line tool for explaining daily equity
profit and loss and preserving reproducible calculation snapshots.

### Attribution and ledger support

- Explain recorded P&L as opening-position P&L, signal P&L, execution P&L and
  signed fees, retaining the unexplained residual as a separate top-level value.
- Return deterministic JSON with component totals and position, strategy/signal
  and fill details. Calculations use integer cents and shares with checked
  signed 64-bit arithmetic, including intermediate operations.
- Accept version 1 UTF-8 TSV ledgers containing opening positions and fills,
  including long and short quantities, zero opening positions and fee rebates.
  The CLI canonicalizes record ordering, integer spellings and line endings.
- Validate unique position keys and fill IDs, matching trades to positions,
  consistent instrument marks, nonnegative prices and nonzero fill quantities.
  Unicode identifiers are supported; bidirectional controls are escaped in JSON.

### Capture and replay

- Provide `capture` and `replay` commands with a caller-selected C++ kernel and
  configurable snapshot storage.
- Capture canonical input, exact kernel output and metadata in immutable,
  content-addressed snapshots using SHA-256 hashes of the input, result and
  executable. Repeated identical captures reuse the verified original snapshot.
- Publish snapshots only after validation through a same-filesystem rename.
  Validate result identities, ledger details and accounting totals before saving.
- Replay verifies snapshot identity, format versions, canonical input, data
  checksums and the selected executable, then requires byte-identical output
  from the recalculation. Preserve the original executable for later replay;
  recompiling the same source can change its checksum.

### Resource limits and storage protection

- Bound ledger input to 1 MiB, records to 4,096 bytes, data rows to 10,000 and
  identifiers to 256 UTF-8 bytes. Reject malformed or oversized input before
  starting the kernel.
- Default kernel execution to a 30-second deadline and a 16 MiB stdout budget;
  expose `--timeout-ms` and `--max-output-bytes` for larger calculations.
  Stop owned kernel processes and clean temporary stages on limit failures.
- Bound replay metadata to 16 KiB and saved input to 1 MiB; verify saved data
  checksums in chunks before parsing within the configured result-byte budget.
- Protect capture and replay staging with validated directory ownership and
  permissions. Reject unsafe ancestry and reparse/symlink paths, use protected
  temporary stages, and leave existing directory permissions unchanged.
- Use a Unix process-group supervisor and Windows Job Objects for bounded
  process lifetimes. Isolate Windows helper compilation and replay staging
  under protected `LOCALAPPDATA`, independently of shared `TEMP` and `TMP`.

### Platform and distribution

- Ship an Elixir escript CLI and a standalone C++17 attribution kernel, with
  build instructions and automated capture/replay checks on Linux and Windows.
- Support Unicode Windows paths and reject filenames that the active Erlang/OTP
  runtime would map to a different path.
- Include a Docker build that runs the C++ and Elixir checks and a packaged CLI
  capture/replay round trip. The versioned image target is
  `ghcr.io/roonil03/pnltrace:0.1.0` for `linux/amd64`.
- Include a sample ledger that explains 1,460 cents of recorded P&L as 1,000 cents
  from opening positions, 500 cents from signals and -40 cents from execution
  and fees, with zero residual.

### Scope and audit boundary

- Version 1 requires externally supplied marks, reference prices and recorded
  P&L in a consistent currency/unit convention. It does not perform FX
  conversion, corporate-action adjustments, fractional-share accounting or
  automatic market-data retrieval.
- Snapshot checksums detect corruption and ordinary edits; they are not digital
  signatures. Protect snapshot storage and trust the caller-selected executable.
