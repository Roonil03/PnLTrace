"""Check and benchmark synthetic v2 execution attribution through the kernel and CLI."""

import argparse
from collections import defaultdict
from copy import deepcopy
from decimal import Decimal
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO))
from examples.exchange_lab.adapter import convert

HORIZONS = (100, 1000, 5000)
KEY_FIELDS = ("instrument", "strategy", "signal")
COMPONENT_FIELDS = ("position_pnl", "signal_pnl", "execution_pnl", "fees")
SPLIT_FIELDS = (
    "decision_to_arrival_pnl", "arrival_to_fill_pnl", "unattributed_execution_pnl"
)
EPOCH = 1_700_000_000_000
MIXED_RESIDUAL_CENTS = 7


def workload(rows, coverage):
    """Build one position, two partial fills and seven quotes per instrument."""
    if rows not in (1_000, 10_000) or coverage not in ("complete", "mixed"):
        raise ValueError("expected 1000 or 10000 rows and complete or mixed coverage")
    export = {
        "currency": "USD",
        "tickSize": {},
        "startMs": EPOCH,
        "endMs": EPOCH + (rows // 10 - 1) * 10_000 + 1000,
        "positions": [],
        "fills": [],
        "quotes": [],
    }
    for index in range(rows // 10):
        instrument = f"I{index:04}"
        timestamp = EPOCH + 10_000 * index
        tick = "0.01" if index % 2 == 0 else "0.05"
        side = "buy" if index % 2 == 0 else "sell"
        key = {"instrument": instrument, "strategy": "lab", "signal": "execution"}
        export["tickSize"][instrument] = tick
        export["positions"].append(dict(
            key, openingQuantity=3 if side == "buy" else -4,
            openingTicks=10_000, closingTicks=10_010,
        ))

        scenario = index % 5 if coverage == "mixed" else 0
        offsets = (
            (0, 50, 50, 200, 1100, 5100, 5101),          # All eligible and fresh.
            (10, 50, 50, 201, 1101, 5100, 5101),        # Missing decision and 100 ms.
            (-101, -101, -101, 200, 1000, 5000, 5101),  # Stale split, 100 ms age boundary.
            (0, 50, 50, 100, 1101, 5101, 5102),        # Mismatch; quote exactly at fill.
            (0, 50, 50, 101, 999, 4999, 5101),         # 101 ms old at longer horizons.
        )[scenario]
        for part, shares, fill_ticks, fee in ((1, 2, 10_004, "0.02"), (2, 3, 10_005, "-0.01")):
            export["fills"].append(dict(
                key, fillId=f"{instrument}-{part}", side=side, shares=shares,
                fillTicks=fill_ticks, decisionTicks=10_001 if scenario == 3 else 10_000,
                fee=fee, decisionMs=timestamp, arrivalMs=timestamp + 50, fillMs=timestamp + 100,
            ))
        quote_ids = ("d", "a", "é", "1", "2", "3", "f")
        ticks = (10_000, 10_001, 10_002, 10_006, 10_003, 10_009, 10_040)
        for suffix, offset, price in zip(quote_ids, offsets, ticks):
            export["quotes"].append(dict(
                instrument=instrument, quoteId=f"{instrument}-{suffix}",
                timeMs=timestamp + offset, priceTicks=price, source="lab",
            ))
    book_value = book_pnl(export)
    if coverage == "mixed":
        book_value += Decimal(MIXED_RESIDUAL_CENTS) / 100
    export["recordedPnl"] = f"{book_value:.2f}"
    return export


def book_pnl(export):
    """Derive the recorded amount from inventory and cash in major currency units."""
    tick_sizes = {instrument: Decimal(size) for instrument, size in export["tickSize"].items()}
    inventory = defaultdict(int)
    closing_marks = {}
    cash = Decimal("0.00")
    for row in export["positions"]:
        instrument = row["instrument"]
        shares = row["openingQuantity"]
        tick_size = tick_sizes[instrument]
        inventory[instrument] += shares
        cash -= shares * row["openingTicks"] * tick_size
        closing_marks[instrument] = row["closingTicks"] * tick_size
    for row in export["fills"]:
        instrument = row["instrument"]
        shares = row["shares"] if row["side"] == "buy" else -row["shares"]
        inventory[instrument] += shares
        cash -= shares * row["fillTicks"] * tick_sizes[instrument] + Decimal(row["fee"])
    return cash + sum(inventory[instrument] * mark for instrument, mark in closing_marks.items())


def model(export):
    """Independent integer oracle. Scan every same-instrument quote at each target."""
    def amount(value):
        return int(Decimal(value) * 100)

    def price(row, field):
        return row[field] * amount(export["tickSize"][row["instrument"]])

    def fields(row):
        return tuple(row[field] for field in KEY_FIELDS)

    def ordered(rows, keys):
        return sorted(rows, key=lambda row: tuple(row[key].encode("utf-8") for key in keys))

    def quote_at(instrument, target, *, after=-1, expected=None):
        candidates = [
            row for row in quotes[instrument] if after < row["time_ms"] <= target
        ]
        if not candidates:
            return {"status": "missing", "quote": None}
        quote = max(candidates, key=lambda row: (row["time_ms"], row["quote_id"].encode("utf-8")))
        status = "ok"
        if target - quote["time_ms"] > 100:
            status = "stale"
        elif expected is not None and quote["price"] != expected:
            status = "mismatch"
        return {"status": status, "quote": quote}

    def totals(values):
        result = {key: sum(value[key] for value in values) for key in COMPONENT_FIELDS}
        result["net_execution_pnl"] = result["execution_pnl"] - result["fees"]
        result["explained_pnl"] = result["position_pnl"] + result["signal_pnl"] + result["net_execution_pnl"]
        return result

    quotes = defaultdict(list)
    for row in export["quotes"]:
        quotes[row["instrument"]].append({
            "quote_id": row["quoteId"], "time_ms": row["timeMs"],
            "price": price(row, "priceTicks"), "source": row["source"],
        })

    positions_by_key = {fields(row): row for row in export["positions"]}
    fills_by_position = defaultdict(list)
    fills = []
    for row in ordered(export["fills"], (*KEY_FIELDS, "fillId")):
        qty = row["shares"] * (1 if row["side"] == "buy" else -1)
        decision_price = price(row, "decisionTicks")
        fill_price = price(row, "fillTicks")
        closing_mark = price(positions_by_key[fields(row)], "closingTicks")
        decision_ms, arrival_ms, fill_ms = (row[name] for name in ("decisionMs", "arrivalMs", "fillMs"))
        instrument = row["instrument"]
        decision = quote_at(instrument, decision_ms, expected=decision_price)
        arrival = quote_at(instrument, arrival_ms)
        markouts = {}
        for horizon in HORIZONS:
            mark = quote_at(instrument, fill_ms + horizon, after=fill_ms)
            mark["pnl"] = qty * (mark["quote"]["price"] - fill_price) if mark["status"] == "ok" else None
            markouts[str(horizon)] = mark
        execution = qty * (decision_price - fill_price)
        complete = decision["status"] == arrival["status"] == "ok"
        arrival_price = arrival["quote"]["price"] if complete else None
        fill = dict(
            zip(KEY_FIELDS, fields(row)), fill_id=row["fillId"], quantity=qty,
            reference_price=decision_price, fill_price=fill_price,
            **totals([{
                "position_pnl": 0, "signal_pnl": qty * (closing_mark - decision_price),
                "execution_pnl": execution, "fees": amount(row["fee"]),
            }]),
            decision_ms=decision_ms, arrival_ms=arrival_ms, fill_ms=fill_ms,
            decision_quote=decision, arrival_quote=arrival, markouts=markouts,
            decision_to_arrival_pnl=qty * (decision_price - arrival_price) if complete else None,
            arrival_to_fill_pnl=qty * (arrival_price - fill_price) if complete else None,
            unattributed_execution_pnl=0 if complete else execution,
        )
        fills.append(fill)
        fills_by_position[fields(row)].append(fill)

    positions = []
    positions_by_signal = defaultdict(list)
    for row in ordered(export["positions"], KEY_FIELDS):
        open_mark = price(row, "openingTicks")
        close_mark = price(row, "closingTicks")
        opening = row["openingQuantity"]
        children = fills_by_position[fields(row)]
        position = dict(
            zip(KEY_FIELDS, fields(row)), opening_quantity=opening,
            closing_quantity=opening + sum(fill["quantity"] for fill in children),
            opening_mark=open_mark, closing_mark=close_mark,
            **totals([
                {"position_pnl": opening * (close_mark - open_mark),
                 "signal_pnl": 0, "execution_pnl": 0, "fees": 0},
                *children,
            ]),
        )
        positions.append(position)
        positions_by_signal[(row["strategy"], row["signal"])].append(position)

    signals = [
        dict(strategy=strategy, signal=signal, **totals(children))
        for (strategy, signal), children in sorted(
            positions_by_signal.items(),
            key=lambda item: tuple(field.encode("utf-8") for field in item[0]),
        )
    ]
    split = {key: sum(fill[key] or 0 for fill in fills) for key in SPLIT_FIELDS}
    split.update(covered_quantity=0, uncovered_quantity=0)
    markouts = {
        str(horizon): dict(pnl=0, covered_quantity=0, missing_quantity=0, stale_quantity=0)
        for horizon in HORIZONS
    }
    for fill in fills:
        label = "covered_quantity" if fill["decision_to_arrival_pnl"] is not None else "uncovered_quantity"
        split[label] += abs(fill["quantity"])
        for horizon, mark in fill["markouts"].items():
            label = {"ok": "covered", "missing": "missing", "stale": "stale"}[mark["status"]]
            markouts[horizon][label + "_quantity"] += abs(fill["quantity"])
            if mark["status"] == "ok":
                markouts[horizon]["pnl"] += mark["pnl"]

    components = totals(positions)
    recorded = amount(export["recordedPnl"])
    return {
        "calculation_version": "2", "currency": export["currency"],
        "reporting_period": {"start_ms": export["startMs"], "end_ms": export["endMs"]},
        "recorded_pnl": recorded, "explained_pnl": components["explained_pnl"],
        "residual": recorded - components["explained_pnl"], "components": components,
        "positions": positions, "signals": signals, "fills": fills,
        "execution_attribution": split, "markouts": markouts,
    }


def match(actual, expected, location="result"):
    """Report the first exact-value or type mismatch without dumping the whole ledger."""
    if type(actual) is not type(expected):
        raise AssertionError(f"{location}: expected {type(expected).__name__}, got {type(actual).__name__}")
    if isinstance(expected, dict):
        if actual.keys() != expected.keys():
            raise AssertionError(f"{location}: expected keys {sorted(expected)}, got {sorted(actual)}")
        for key, value in expected.items():
            match(actual[key], value, f"{location}.{key}")
    elif isinstance(expected, list):
        if len(actual) != len(expected):
            raise AssertionError(f"{location}: expected {len(expected)} records, got {len(actual)}")
        for index, value in enumerate(expected):
            match(actual[index], value, f"{location}[{index}]")
    elif actual != expected:
        if isinstance(expected, bytes):
            differing = next(
                (index for index, (left, right) in enumerate(zip(actual, expected)) if left != right),
                min(len(actual), len(expected)),
            )
            raise AssertionError(
                f"{location}: bytes differ at offset {differing} "
                f"(expected {len(expected)} bytes, got {len(actual)})"
            )
        raise AssertionError(f"{location}: expected {expected!r}, got {actual!r}")


def run(command):
    started = time.perf_counter()
    output = subprocess.run(command, capture_output=True, check=False)
    elapsed_ms = (time.perf_counter() - started) * 1000
    if output.returncode:
        raise RuntimeError(f"{command[0]} failed: {output.stderr.decode('utf-8', 'replace').strip()}")
    return output.stdout, elapsed_ms


def kernel_peak_rss(kernel, ledger):
    """Measure the standalone kernel in a separate invocation."""
    if os.name == "nt":
        import ctypes
        from ctypes import wintypes

        class Counters(ctypes.Structure):
            _fields_ = [
                ("cb", wintypes.DWORD),
                ("page_faults", wintypes.DWORD),
                ("peak_working_set", ctypes.c_size_t),
                ("working_set", ctypes.c_size_t),
                ("peak_paged_pool", ctypes.c_size_t),
                ("paged_pool", ctypes.c_size_t),
                ("peak_nonpaged_pool", ctypes.c_size_t),
                ("nonpaged_pool", ctypes.c_size_t),
                ("pagefile", ctypes.c_size_t),
                ("peak_pagefile", ctypes.c_size_t),
            ]

        read_memory = ctypes.WinDLL("psapi", use_last_error=True).GetProcessMemoryInfo
        read_memory.argtypes = (wintypes.HANDLE, ctypes.POINTER(Counters), wintypes.DWORD)
        read_memory.restype = wintypes.BOOL
        with subprocess.Popen([kernel, ledger], stdout=subprocess.DEVNULL) as process:
            if process.wait():
                raise RuntimeError("kernel failed during the memory measurement")
            # CPython retains the process handle after wait, even for a kernel that exits immediately.
            memory = Counters()
            memory.cb = ctypes.sizeof(memory)
            if not read_memory(int(process._handle), ctypes.byref(memory), memory.cb):
                raise ctypes.WinError(ctypes.get_last_error())
            return memory.peak_working_set

    on_mac = sys.platform == "darwin"
    timer = "/usr/bin/time" if on_mac else shutil.which("time")
    if timer is None:
        raise RuntimeError("install GNU time to measure kernel peak RSS")
    options = ["-l"] if on_mac else ["-f", "%M"]
    timing = subprocess.run(
        [timer, *options, kernel, ledger], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        check=False,
    )
    if timing.returncode:
        raise RuntimeError(f"kernel memory measurement failed: {timing.stderr.decode().strip()}")
    if on_mac:
        peak = re.search(rb"(\d+)\s+maximum resident set size", timing.stderr)
        if peak is None:
            raise RuntimeError("system time did not report the kernel's maximum resident set size")
        return int(peak[1])
    return int(timing.stderr.splitlines()[-1]) * 1024


def capture_and_replay(cli, kernel, ledger, store, expected):
    shared = ["--kernel", kernel, "--store", store]
    identity, capture_ms = run([*cli, "capture", "--input", ledger, *shared])
    identity = identity.decode("ascii").strip()
    if not re.fullmatch("[0-9a-f]{64}", identity):
        raise AssertionError(f"invalid snapshot identity: {identity!r}")
    snapshot = store / identity
    replayed, replay_ms = run([*cli, "replay", identity, *shared])
    match((snapshot / "input.tsv").read_bytes(), ledger.read_bytes(), "canonical snapshot ledger")
    match((snapshot / "result.json").read_bytes(), expected, "snapshot result bytes")
    match(replayed, expected, "replayed result bytes")
    size = sum((snapshot / file).stat().st_size for file in ("input.tsv", "result.json", "metadata.json"))
    return identity, capture_ms, replay_ms, size


def timings(samples):
    ordered = sorted(samples)
    return {
        "p50": round(statistics.median(ordered), 3),
        "p95": round(ordered[math.ceil(0.95 * len(ordered)) - 1], 3),
    }


def benchmark(root, cli, kernel, repeats, rows, coverage):
    directory = root / f"{rows}-{coverage}"
    directory.mkdir()
    export = workload(rows, coverage)
    ledger = directory / "input.tsv"
    ledger.write_bytes(convert(export))
    expected = model(export)
    residual = 0 if coverage == "complete" else MIXED_RESIDUAL_CENTS
    match(expected["residual"], residual, "workload book residual")
    kernel_ms, capture_ms, replay_ms = [], [], []
    initial_output = None
    initial_snapshot = None
    for iteration in range(repeats):
        output, elapsed = run([kernel, ledger])
        kernel_ms.append(elapsed)
        if initial_output is None:
            match(json.loads(output), expected, "kernel result")
            initial_output = output
        else:
            match(output, initial_output, "repeated kernel bytes")
        identity, capture, replay, size = capture_and_replay(
            cli, kernel, ledger, directory / f"store-{iteration}", output,
        )
        if initial_snapshot is None:
            initial_snapshot = (identity, size)
        else:
            match((identity, size), initial_snapshot, "repeated snapshot identity and size")
        capture_ms.append(capture)
        replay_ms.append(replay)

    return {
        "data_rows": rows, "coverage": coverage, "repeats": repeats,
        "kernel_ms": timings(kernel_ms), "capture_ms": timings(capture_ms), "replay_ms": timings(replay_ms),
        "kernel_peak_rss_bytes": kernel_peak_rss(kernel, ledger),
        "snapshot_bytes": initial_snapshot[1],
        "input_bytes": ledger.stat().st_size, "result_bytes": len(initial_output),
        "result_sha256": hashlib.sha256(initial_output).hexdigest(),
        "byte_identical_replay": True, "snapshot_id": initial_snapshot[0],
        "execution_attribution": expected["execution_attribution"], "markouts": expected["markouts"],
        "recorded_pnl": expected["recorded_pnl"], "explained_pnl": expected["explained_pnl"],
        "residual": expected["residual"], "components": expected["components"],
    }


def arrival_change(root, cli, kernel):
    sample = REPO / "examples/exchange_lab/sample.json"
    original = json.loads(sample.read_text(encoding="utf-8"))
    changed = deepcopy(original)
    winner = next(row for row in changed["quotes"] if row["quoteId"] == "a-arr-z")
    winner["priceTicks"] += 10  # ALFA uses one-cent ticks.
    outcomes = []
    for name, export in (("before", original), ("after", changed)):
        ledger = root / f"arrival-{name}.tsv"
        ledger.write_bytes(convert(export))
        result, _ = run([kernel, ledger])
        actual = json.loads(result)
        match(actual, model(export), "arrival change result")
        identity, *_ = capture_and_replay(cli, kernel, ledger, root / f"arrival-{name}", result)
        outcomes.append((identity, actual))

    (old_identity, old), (new_identity, new) = outcomes
    if old_identity == new_identity:
        raise AssertionError("changed arrival quote retained the original snapshot ID")
    deltas = {
        field: new["execution_attribution"][field] - old["execution_attribution"][field]
        for field in SPLIT_FIELDS
    }
    match(deltas, dict(zip(SPLIT_FIELDS, (-50, 50, 0))), "arrival quote change in cents")
    for field in ("components", "recorded_pnl", "explained_pnl", "residual", "markouts"):
        match(new[field], old[field], f"arrival change {field}")
    return {"deltas_cents": deltas, "original_snapshot_id": old_identity, "changed_snapshot_id": new_identity}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kernel", required=True, type=Path, help="path to the Release kernel")
    parser.add_argument("--cli", default=Path("pnltrace"), type=Path, help="path to the built PnLTrace escript")
    parser.add_argument("--escript", default="escript", help="escript executable")
    parser.add_argument("--repeats", default=10, type=int, help="samples per workload (default: 10)")
    parser.add_argument("--scratch", type=Path, help="parent directory for temporary benchmark files")
    parser.add_argument("--sample-only", action="store_true", help="verify only the five-share capture and replay")
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("--repeats must be positive")
    cli = [args.escript, args.cli.resolve(strict=True)]
    kernel = args.kernel.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="execution-benchmark-", dir=args.scratch) as scratch:
        workloads = []
        if not args.sample_only:
            for rows in (1000, 10000):
                for coverage in ("complete", "mixed"):
                    print(f"Checking {rows} rows with {coverage} coverage", file=sys.stderr)
                    workloads.append(benchmark(Path(scratch), cli, kernel, args.repeats, rows, coverage))
        result = {"workloads": workloads, "arrival_change": arrival_change(Path(scratch), cli, kernel)}
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()