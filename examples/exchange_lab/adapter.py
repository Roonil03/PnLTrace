"""Convert the synthetic Exchange Lab JSON export to canonical PnLTrace v2 TSV."""

import argparse
import json
from pathlib import Path
import re
import sys


INT64_MAX = 2**63 - 1
DATA_ROW_LIMIT = 10_000
INPUT_BYTE_LIMIT = 1_048_576


def bounded_integer(value, name, minimum=-2**63):
    if type(value) is not int or not minimum <= value <= INT64_MAX:
        raise ValueError(f"{name} must be an integer between {minimum} and {INT64_MAX}")
    return value


def cents(value, name, minimum=-2**63):
    if not isinstance(value, str) or not re.fullmatch(r"-?[0-9]{1,17}\.[0-9]{2}", value):
        raise ValueError(f"{name} must be a decimal string with two fractional digits")
    return bounded_integer(int(value.replace(".", "")), name, minimum)


def identifier(value, name):
    if (
        not isinstance(value, str)
        or not 1 <= len(value.encode("utf-8")) <= 256
        or any(ord(char) < 32 or 127 <= ord(char) <= 159 for char in value)
    ):
        raise ValueError(f"{name} must be a valid TSV identifier")
    return value


def position_key(row):
    return tuple(identifier(row[name], name) for name in ("instrument", "strategy", "signal"))


def convert(export):
    currency = export["currency"]
    if not isinstance(currency, str) or not re.fullmatch("[A-Z]{3}", currency):
        raise ValueError("currency must be a three-letter uppercase code")
    tick_sizes = {
        identifier(instrument, "instrument"): cents(tick, "tick size", 1)
        for instrument, tick in export["tickSize"].items()
    }
    start = bounded_integer(export["startMs"], "startMs", 0)
    end = bounded_integer(export["endMs"], "endMs", start + 1)
    header = ("V", 2, cents(export["recordedPnl"], "recordedPnl"), currency, start, end)

    def price(row, name):
        ticks = bounded_integer(row[name], name, 0)
        return bounded_integer(ticks * tick_sizes[row["instrument"]], name, 0)

    positions = [
        ("P", *position_key(row), bounded_integer(row["openingQuantity"], "openingQuantity"),
         price(row, "openingTicks"), price(row, "closingTicks"))
        for row in export["positions"]
    ]
    fills = []
    for row in export["fills"]:
        side = row["side"]
        if side not in ("buy", "sell"):
            raise ValueError("side must be buy or sell")
        quantity = bounded_integer(row["shares"], "shares", 1)
        decision = bounded_integer(row["decisionMs"], "decisionMs", 0)
        arrival = bounded_integer(row["arrivalMs"], "arrivalMs", decision)
        fill = bounded_integer(row["fillMs"], "fillMs", max(start, arrival))
        if fill >= end or fill > INT64_MAX - 5_000:
            raise ValueError("fillMs must be inside the reporting period and allow the 5000 ms markout")
        fills.append(
            ("T", *position_key(row), identifier(row["fillId"], "fillId"),
             quantity if side == "buy" else -quantity,
             price(row, "fillTicks"), price(row, "decisionTicks"), cents(row["fee"], "fee"),
             decision, arrival, fill)
        )

    quotes = [
        ("Q", identifier(row["instrument"], "instrument"), identifier(row["quoteId"], "quoteId"),
         bounded_integer(row["timeMs"], "timeMs", 0), price(row, "priceTicks"),
         identifier(row["source"], "source"))
        for row in export["quotes"]
    ]
    if len(positions) + len(fills) + len(quotes) > DATA_ROW_LIMIT:
        raise ValueError(f"ledger exceeds the {DATA_ROW_LIMIT} data row limit")

    ordered = [
        header,
        *sorted(positions, key=lambda row: tuple(field.encode("utf-8") for field in row[1:4])),
        *sorted(fills, key=lambda row: tuple(field.encode("utf-8") for field in row[1:5])),
        *sorted(quotes, key=lambda row: (row[1].encode("utf-8"), row[3], row[2].encode("utf-8"))),
    ]
    ledger = "".join("\t".join(map(str, row)) + "\n" for row in ordered).encode("utf-8")
    if len(ledger) > INPUT_BYTE_LIMIT:
        raise ValueError(f"ledger exceeds the {INPUT_BYTE_LIMIT} input byte limit")
    return ledger


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path, help="synthetic JSON export")
    parser.add_argument("output", type=Path, help="canonical v2 TSV output")
    args = parser.parse_args()
    try:
        ledger = convert(json.loads(args.export.read_text(encoding="utf-8")))
        args.output.write_bytes(ledger)
    except (OSError, TypeError, ValueError, KeyError) as error:
        sys.exit(f"exchange lab: {error}")


if __name__ == "__main__":
    main()