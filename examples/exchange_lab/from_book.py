"""Map a nominal Exchange Lab book run to the PnLTrace adapter interchange."""

import argparse
from decimal import Decimal
from importlib.util import module_from_spec, spec_from_file_location
import json
from pathlib import Path
import sys


OWNER = "demo-buyer"
ORDER = "buy-five"
INSTRUMENT = "LAB"
STRATEGY = "nominal-book"
CURRENCY = "USD"
PRICE_PER_TICK = "0.05"
EPOCH_MS = 1_700_000_000_000
MS_PER_TICK = 50
DECISION_TICK = 0
ARRIVAL_TICK = 1
END_TICK = 103


def read_book_module(book_file):
    spec = spec_from_file_location("exchange_lab_book_demo", book_file)
    if spec is None or spec.loader is None:
        raise ValueError("supply the path to Exchange Lab's exchange_lab/book.py")
    book = module_from_spec(spec)
    sys.modules[spec.name] = book
    spec.loader.exec_module(book)
    return book


def nominal_records(book):
    """Collect the native Event and BookSnapshot records for one nominal order."""
    order_book = book.OrderBook()

    def ask(tick, order_id, price, shares=5):
        order_book.apply(book.OrderIntent(tick, "maker", order_id, book.Side.SELL, price, shares))

    def replace_ask(tick, previous, order_id, price, shares=5):
        order_book.apply(book.CancelIntent(tick, "maker", previous))
        ask(tick, order_id, price, shares)

    # Snapshot ticks belong to this observation schedule. BookSnapshot has no tick field.
    order_book.apply(book.OrderIntent(0, "bidder", "opening-bid", book.Side.BUY, 1999, 5))
    ask(0, "decision-ask", 2000)
    observations = [(0, order_book.snapshot())]
    replace_ask(1, "decision-ask", "arrival-ask", 2001)
    observations.append((1, order_book.snapshot()))

    replace_ask(2, "arrival-ask", "first-part", 2002, 2)
    ask(2, "second-part", 2003, 3)
    order_book.apply(book.OrderIntent(2, OWNER, ORDER, book.Side.BUY, 2003, 5))
    ask(4, "short-horizon", 2004)
    observations.append((4, order_book.snapshot()))
    replace_ask(22, "short-horizon", "medium-horizon", 2006)
    observations.append((22, order_book.snapshot()))
    replace_ask(102, "medium-horizon", "closing-ask", 2008)
    observations.append((102, order_book.snapshot()))
    return order_book.events, observations


def interchange(events, observations):
    def unix_ms(logical_tick):
        return EPOCH_MS + logical_tick * MS_PER_TICK

    # Use the best ask as this buy's reference series at every observation.
    best_asks = {tick: snapshot.asks[0] for tick, snapshot in observations if snapshot.asks}
    decision_price = best_asks[DECISION_TICK].price
    position_key = {"instrument": INSTRUMENT, "strategy": STRATEGY, "signal": ORDER}
    fills = [
        dict(
            position_key,
            fillId=f"{event.owner}:{event.order_id}:{event.sequence:08d}",
            side=event.side.value,
            shares=event.quantity,
            fillTicks=event.price,
            decisionTicks=decision_price,
            fee="0.00",
            decisionMs=unix_ms(DECISION_TICK),
            arrivalMs=unix_ms(ARRIVAL_TICK),
            fillMs=unix_ms(event.tick),
        )
        for event in events
        if event.kind.value == "fill" and (event.owner, event.order_id) == (OWNER, ORDER)
    ]
    quotes = [
        {
            "instrument": INSTRUMENT,
            "quoteId": f"best-ask-{tick:06}",
            "timeMs": unix_ms(tick),
            "priceTicks": ask.price,
            "source": f"exchange-lab:best-ask:{ask.order_id}",
        }
        for tick, ask in best_asks.items()
    ]
    snapshots = dict(observations)
    closing_price = best_asks[END_TICK - 1].price
    opening_qty, opening_value = account_value(snapshots[0], decision_price)
    _, closing_value = account_value(snapshots[END_TICK - 1], closing_price)
    recorded_pnl = (closing_value - opening_value) * Decimal(PRICE_PER_TICK)
    return {
        "currency": CURRENCY, "tickSize": {INSTRUMENT: PRICE_PER_TICK},
        "recordedPnl": f"{recorded_pnl:.2f}", "startMs": unix_ms(0), "endMs": unix_ms(END_TICK),
        "positions": [
            dict(position_key, openingQuantity=opening_qty, openingTicks=decision_price,
                 closingTicks=closing_price),
        ],
        "fills": fills, "quotes": quotes,
    }


def account_value(snapshot, mark):
    account = next((row for row in snapshot.accounts if row.owner == OWNER), None)
    if account is None:
        return 0, 0
    return account.position, account.cash + account.position * mark


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--book-source", required=True, type=Path, help="path to Exchange Lab's book.py")
    parser.add_argument("output", type=Path, help="JSON interchange output")
    args = parser.parse_args()
    try:
        export = interchange(*nominal_records(read_book_module(args.book_source)))
        args.output.write_text(json.dumps(export, indent=2) + "\n", encoding="utf-8")
    except (OSError, ValueError) as error:
        parser.exit(1, f"exchange lab book demo: {error}\n")


if __name__ == "__main__":
    main()