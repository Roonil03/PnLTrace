# Read a P&L snapshot

Start the viewer on the computer where you will open the browser. It listens on loopback, a network address that reaches only that computer. Inside Docker, that address reaches only the container. A snapshot holds the saved ledger, its calculated result and the information needed to check them. Use the command line to capture one. [Viewer quick start](../README.md#open-a-snapshot-in-the-local-viewer)

Choose a snapshot and open **Overview**. Read the recorded P&L from the books, the amount the calculator explains, and the difference still to account for. For the corrected ACME example, the books record 1,340 cents and the components explain 1,327 cents. The remaining 13 cents are the residual.

![Corrected ACME ledger showing 1,327 cents explained against 1,340 cents recorded](images/dashboard.webp)

On a narrow screen, the navigation moves above the ledger. Swipe or scroll inside a wide table to see its other columns. [Phone view](images/mobile.webp)

## Follow a contribution

| Start here | What to look for |
| --- | --- |
| Scrips | Pick an instrument to see how its opening position and trades contributed. |
| Strategies | Find a strategy and follow its contribution down to trades. |
| Signals | Inspect the fills associated with a trading signal. |
| Fills | Find an individual buy or sell and check its quantity, prices and fee. |
| Compare | Put two saved results side by side and look for changed positions or fills. |
| Benchmark preview | Try another reference price for one fill. The reference price is the price against which you judge the actual trade. |

You can read a saved result with a different calculator build. To verify replay or preview a reference price, supply the original calculator executable on a compatible operating system.

A scrip is an instrument. Open its detail to see contributions from its strategies, signals, and individual fills. One fill is one completed buy or sell. The same P&L appears at several levels of detail. Adding these levels together would count trades more than once.

Open a fill from the instrument detail. Use the return link above the heading or the browser’s Back button to return to that instrument. If several scrips share the same highest and lowest contribution, the overview reports the tie.

![The corrected ACME sell fill with its price, reference price, fee and P&L components](images/drilldown.webp)

- **Opening-position P&L** values the opening shares at the change in the mark [price used to value a position].
- **Signal P&L** is signed fill quantity times closing mark minus reference price, with the price difference calculated first.
- **Gross execution P&L** is signed fill quantity times reference price minus fill price, again taking the price difference first. Positive means a better fill than the reference, for a buy or a sell.
- **Net execution P&L** subtracts signed fees from gross execution. A negative fee is a rebate and raises explained P&L. The waterfall uses the fee's contribution, so a charged fee appears below zero.
- **Explained P&L** adds opening, signal and net execution P&L. The **residual** adds the difference needed to reach the recorded P&L in the books. The ledger supplies one recorded amount, so neither recorded P&L nor residual can be assigned to individual scrips from these inputs.
- **Fill count** counts completed trades. **Gross buy and sell values** sum absolute traded shares times fill price separately by side, before fees. Best and worst scrip contributions rank explained P&L across instruments.
- **Execution basis points** measure gross execution improvement against reference trade value. One basis point is 0.01%. For fills with positive reference prices, divide their total gross execution P&L by the sum of absolute quantity times reference price, then multiply by 10,000. A zero denominator gives an unavailable rate. An aggregate uses the combined numerator and denominator. On the original ACME buy, -20 / 50,000 × 10,000 = -4 basis points.

## Compare a correction

Capture both versions of your own ledger. In Compare, select the original as the baseline and the correction as the second snapshot. Confirm their reporting periods match. Capture time records when the command ran. The example shown below uses two synthetic version 1 snapshots.

![Comparison of the original and corrected ACME snapshots with a 133-cent drop in explained P&L](images/comparison.webp)

The correction changes the first buy, credits a five-cent rebate, and adds a hedge position and sell fill for ACME. Explained profit falls from 1,460 to 1,327 cents, a change of -133. The books fall from 1,460 to 1,340 cents, a change of -120. The residual therefore increases by 13 cents.

Compare position keys and fill IDs to locate added, removed and changed rows. Check differences in scope, calculation version, and calculator executable checksum before interpreting the changes. Version 1 ledgers omit currency. When both snapshots lack currency information, the viewer shows raw differences in cents. Confirm that both source ledgers use the same currency before interpreting those differences. The viewer shows monetary changes as unavailable if only one snapshot specifies a currency or the currencies differ.

## Try a different reference price

In the benchmark preview, choose the original ACME fill and enter 10,010 cents in place of 10,000. The original calculator now assigns 450 cents to the signal and +30 cents to gross execution. The 50-cent change in one component offsets the change in the other. Explained P&L stays at 1,460 and the residual stays at zero. The preview is a hypothetical calculation using a temporary input. It creates no saved snapshot.

![Saved and preview values showing 50 cents moving from signal to execution](images/benchmark.webp)

## Inspect a parent order

Generate the version 3 order in the quick start and open Overview. Under **Parent order shortfall**, follow the intended, filled and remaining share counts across one row. The filled cost uses actual trade prices. The opportunity cost uses the eligible price at the order’s evaluation horizon. A stale or missing price leaves its cost unavailable. Open a fill to see its parent ID. The recorded and explained totals above contain only booked P&L. [Schema and worked 100-share order](../text-context.md)

## What the data can support

| Future metric | Additional data needed |
| --- | --- |
| Realized trade win rate and profit factor | Entry and exit matches, a rule for closing lots, and costs allocated to each completed trade. |
| Short- and long-term capital gains (STCG and LTCG) | Dated tax lots, cost basis, disposal matches, adjustments, jurisdiction and the applicable holding-period rules. |
| Itemized securities transaction tax (STT) | Contract-note tax line items per fill, or taxable amounts, dates, instruments and applicable rates. One total fee cannot identify the tax. |

These metrics are omitted from the viewer. The comparison and waterfall describe supplied trades and prices. They cannot establish what caused a strategy to succeed.

## How the viewer is built

The viewer uses HTML, CSS and JavaScript bundled in the Elixir command. It uses fonts already on the computer. The navigation artwork is a small wireframe terrain rendered ahead of time. Its fine lines echo the rules on a printed ledger. The shape is decorative and contains no financial data. The viewer shows the still version when the browser requests reduced motion.

The browser can reuse unchanged interface files after asking the viewer whether they have changed. Snapshot responses use `Cache-Control: no-store`. The page asks search engines to skip it. Its share image contains only the project name and artwork.

If you edit the JavaScript or CSS, run these commands from the repository root with Node.js 22 and npm installed. Commit the readable source and its generated files together. Ordinary CLI builds use the copies already in the repository.

```sh
npm ci --prefix assets
npm --prefix assets run build
npm --prefix assets run check
mix escript.build
```

With the local browser suite and Chrome installed, run `node --test test/viewer_browser.mjs` to check drill-down navigation, keyboard focus and benchmark results. Set `PNLTRACE_BROWSER` to the Chrome executable if it is in a different location.

To redraw the terrain and share image after editing the generator, use Go 1.23 or later and run `go -C tools/viewer-terrain run . ../../priv/viewer`. The viewer needs only the finished images. [Line drawing engine](https://github.com/fogleman/ln)

Version 2 fills also show source quotes, execution costs and post-fill markouts. [Trace a timestamped fill](execution.md)
