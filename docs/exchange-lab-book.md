# Map Exchange Lab book records to PnLTrace

The [book example](../examples/exchange_lab/from_book.py) runs one nominal order against the adjacent Exchange Lab's `exchange_lab/book.py` and passes the resulting `Event` and `BookSnapshot` records into the PnLTrace adapter interchange.

From the PnLTrace checkout, supply the path to `book.py` in your Exchange Lab checkout. Build the Release kernel and CLI using the [repository build instructions](../README.md#build-and-run).

```sh
python3 -B examples/exchange_lab/from_book.py --book-source ../AdverserialExchangeSecurityLab/exchange_lab/book.py build/exchange-book.json
python3 -B examples/exchange_lab/adapter.py build/exchange-book.json build/exchange-book.tsv
escript pnltrace capture --input build/exchange-book.tsv --kernel build/pnltrace-kernel --store snapshots
```

The exporter filters to `fill` events with the incoming order's owner and order ID. This uses the aggressor's perspective, so both partial fills are buys. Their IDs include the owner, order ID, and native event sequence. Quote IDs identify the observed snapshot tick. Each quote's source carries the chosen side and resting order ID.

The example declares one logical tick as 50 ms and maps tick zero to Unix time 1,700,000,000,000 ms. The observation schedule supplies ticks for the native snapshots. The order context supplies the decision and arrival ticks, instrument and strategy. Because this example tracks a buy, it takes the best ask from every observed book and uses that series for decision, arrival, and markouts. The tick size is USD 0.05, so a book price of 2,002 becomes 10,010 cents. The example uses the first and last best asks as marks and supplies zero fees. Recorded P&L comes from the change in the buyer's native cash and marked position between the opening and closing snapshots.

The native book fills two shares at 2,002 ticks and three shares at 2,003 ticks. The expected result is 135 cents explained with zero residual. Gross execution is −65 cents, split into −25 from decision to arrival and −40 from arrival to fill. The 100, 1,000 and 5,000 ms markouts are +35, +85 and +135 cents.