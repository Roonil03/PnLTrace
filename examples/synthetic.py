"""Generate a hypothetical order for the public PnLTrace walkthrough."""
import argparse
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--version", type=int, choices=(1, 2, 3), default=3)
    parser.add_argument("--side", choices=("buy", "sell"), default="buy")
    parser.add_argument("--intended", type=int, default=100)
    parser.add_argument("--filled", type=int, default=60)
    args = parser.parse_args()
    if not 0 <= args.filled <= args.intended or not 1 <= args.intended <= 10**9:
        parser.error("use 1 to 1,000,000,000 intended shares and 0 to intended filled shares")

    direction = 1 if args.side == "buy" else -1
    qty = direction * args.filled
    decision, fill, closing, horizon_price = 1000, 1003, 1010, 1008
    fee = 6 if qty else 0
    cash = -qty * fill - fee
    booked = cash + qty * closing
    header = ["V", args.version, booked]
    key = ["ACME", "demo", "open"]
    trade = ["T", *key, "fill-a", qty, fill, decision, fee]
    origin = 1_700_000_000_000
    decision_ms, arrival_ms, fill_ms, horizon_ms = (origin + offset for offset in (0, 50, 100, 1100))
    if args.version >= 2:
        header.extend(["USD", origin, origin + 2000])
        trade.extend([decision_ms, arrival_ms, fill_ms])
    rows = [header, ["P", *key, 0, decision, closing]]
    if args.version == 3:
        trade.append("order-a")
    if qty:
        rows.append(trade)
    if args.version >= 2:
        for name, when, price in [("decision", decision_ms, decision), ("arrival", arrival_ms, 1001),
                                   ("evaluation", horizon_ms, horizon_price)]:
            rows.append(["Q", key[0], name, when, price, "synthetic"])
    if args.version == 3:
        rows.append(["O", "order-a", *key, args.side, args.intended, decision, decision_ms, horizon_ms])

    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open("x", encoding="utf-8", newline="\n") as output:
        for row in rows:
            output.write("\t".join(map(str, row)) + "\n")


if __name__ == "__main__":
    main()
