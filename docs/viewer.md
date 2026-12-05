# Read a P&L snapshot

Use the [viewer quick start](../README.md#open-a-snapshot-in-the-local-viewer) to open the snapshot store on this computer. The viewer reads existing snapshots. Capture an input file with the CLI to add a snapshot. Run the browser and viewer on the same host. The viewer listens on loopback. Inside Docker, that address belongs to the container. For desktop use, launch the viewer on the host. Reading saved results works across calculator builds; replay and benchmark preview require the original executable and a compatible operating system.

![ACME dashboard with opening, signal, execution and fee contributions bridging to recorded P&L](images/dashboard.png)

## Follow a contribution

A scrip is an instrument. Open its detail to see contributions from its strategies, signals, and individual fills. One fill is one completed buy or sell. The same P&L appears at several levels of detail. Adding these levels together would count trades more than once.

![ACME detail with trades from the corrected snapshot](images/drilldown.png)

- **Opening-position P&L** values the opening shares at the change in the mark [price used to value a position].
- **Signal P&L** is signed fill quantity times closing mark minus reference price, with the price difference calculated first.
- **Gross execution P&L** is signed fill quantity times reference price minus fill price, again taking the price difference first. Positive means a better fill than the reference, for a buy or a sell.
- **Net execution P&L** subtracts signed fees from gross execution. A negative fee is a rebate and raises explained P&L. The waterfall uses the fee's contribution, so a charged fee appears below zero.
- **Explained P&L** adds opening, signal and net execution P&L. The **residual** adds the difference needed to reach the recorded P&L in the books. The ledger supplies one recorded amount, so neither recorded P&L nor residual can be assigned to individual scrips from these inputs.
- **Fill count** counts completed trades. **Gross buy and sell values** sum absolute traded shares times fill price separately by side, before fees. Best and worst scrip contributions rank explained P&L across instruments.
- **Execution basis points** measure gross execution improvement against reference trade value. One basis point is 0.01%. For fills with positive reference prices, divide their total gross execution P&L by the sum of absolute quantity times reference price, then multiply by 10,000. A zero denominator gives an unavailable rate. An aggregate uses the combined numerator and denominator. On the original ACME buy, -20 / 50,000 × 10,000 = -4 basis points.

## Compare a correction

The two bundled ledgers describe the same synthetic period. With the original ACME snapshot already captured, capture the correction in a separate terminal:

```sh
./pnltrace capture --input examples/trades-corrected.tsv --kernel ./build/pnltrace-kernel --store snapshots
```

On Windows use `escript pnltrace capture --input examples/trades-corrected.tsv --kernel "$kernel" --store snapshots` after setting `$kernel` as in the quick start. Open comparison, select the original as the baseline and the correction as the second snapshot. Confirm that their reporting periods match. Capture time records when the program ran. It cannot tell you which trading period the ledger covers.

![Side-by-side comparison of the original and corrected ACME snapshots](images/comparison.png)

The correction changes the first buy, credits a five-cent rebate, and adds a hedge position and sell fill for ACME. Explained profit falls from 1,460 to 1,327 cents, a change of -133. The books fall from 1,460 to 1,340 cents, a change of -120. The residual therefore increases by 13 cents.

Compare position keys and fill IDs to locate added, removed and changed rows. Check differences in scope, calculation version, and calculator executable checksum before interpreting the changes. Version 1 ledgers omit currency. When both snapshots lack currency information, the viewer shows raw differences in cents. Confirm that both source ledgers use the same currency before interpreting those differences. The viewer shows monetary changes as unavailable if only one snapshot specifies a currency or the currencies differ.

## Try a different reference price

In the benchmark preview, choose the original ACME fill and enter 10,010 cents in place of 10,000. The original calculator now assigns 450 cents to the signal and +30 cents to gross execution. The 50-cent change in one component offsets the change in the other. Explained P&L stays at 1,460 and the residual stays at zero. The preview is a hypothetical calculation using a temporary input. It creates no saved snapshot.

## What the data can support

| Future metric | Additional data needed |
| --- | --- |
| Realized trade win rate and profit factor | Entry and exit matches, a rule for closing lots, and costs allocated to each completed trade. |
| Short- and long-term capital gains (STCG and LTCG) | Dated tax lots, cost basis, disposal matches, adjustments, jurisdiction and the applicable holding-period rules. |
| Itemized securities transaction tax (STT) | Contract-note tax line items per fill, or taxable amounts, dates, instruments and applicable rates. One total fee cannot identify the tax. |
| Cost of unfilled orders | Order quantities, timestamps, cancels, actual fills, and a stated benchmark for the unfilled portion. |

These metrics are omitted from the viewer. The comparison and waterfall describe supplied trades and prices. They cannot establish what caused a strategy to succeed.
