"""Run with python3 -m unittest discover -s test -p execution_benchmark_test.py."""

from copy import deepcopy
import json
from pathlib import Path
import sys
import unittest

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO))

from examples.exchange_lab.adapter import convert
from tools.execution_benchmark import match, model, timings, workload


SAMPLE = REPO / "examples/exchange_lab/sample.json"


class ExchangeLabTest(unittest.TestCase):
    def setUp(self):
        self.export = json.loads(SAMPLE.read_text(encoding="utf-8"))

    def test_sample_adapter_matches_canonical_tsv(self):
        expected = SAMPLE.with_suffix(".tsv").read_text(encoding="utf-8").encode("utf-8")
        self.assertEqual(convert(self.export), expected)
        for records in ("positions", "fills", "quotes"):
            self.export[records].reverse()
        self.assertEqual(convert(self.export), expected)

    def test_adapter_rejects_inexact_or_out_of_range_source_units(self):
        for tick, diagnostic in (
            ("0.005", "two fractional digits"),
            ("0.00", "tick size"),
            ("50000000000000000.00", "openingTicks"),
        ):
            with self.subTest(tick=tick):
                source = deepcopy(self.export)
                source["tickSize"]["BETA"] = tick
                with self.assertRaisesRegex(ValueError, diagnostic):
                    convert(source)
        for fee in (0.20, "1e-2", "0.001"):
            with self.subTest(fee=fee):
                source = deepcopy(self.export)
                source["fills"][0]["fee"] = fee
                with self.assertRaisesRegex(ValueError, "two fractional digits"):
                    convert(source)

    def test_adapter_rejects_invalid_event_order_and_side(self):
        for name, invalid in (("currency", "usd"), ("endMs", 3300)):
            with self.subTest(field=name):
                source = deepcopy(self.export)
                source[name] = invalid
                with self.assertRaises(ValueError):
                    convert(source)
        for name, invalid in (("arrivalMs", 2999), ("side", "short"), ("shares", True)):
            with self.subTest(field=name):
                source = deepcopy(self.export)
                source["fills"][0][name] = invalid
                with self.assertRaisesRegex(ValueError, name):
                    convert(source)

    def test_sample_oracle_matches_hand_calculation(self):
        result = model(self.export)
        self.assertEqual((result["recorded_pnl"], result["explained_pnl"], result["residual"]), (637, 630, 7))
        self.assertEqual(result["components"], {
            "position_pnl": 600, "signal_pnl": 25, "execution_pnl": 20, "fees": 15,
            "net_execution_pnl": 5, "explained_pnl": 630,
        })
        self.assertEqual(result["execution_attribution"], {
            "decision_to_arrival_pnl": -10,
            "arrival_to_fill_pnl": -10,
            "unattributed_execution_pnl": 40,
            "covered_quantity": 5,
            "uncovered_quantity": 5,
        })
        self.assertEqual(result["markouts"], {
            "100": dict(pnl=10, covered_quantity=5, missing_quantity=5, stale_quantity=0),
            "1000": dict(pnl=-30, covered_quantity=5, missing_quantity=0, stale_quantity=5),
            "5000": dict(pnl=90, covered_quantity=5, missing_quantity=0, stale_quantity=5),
        })
        buy, sell_one, sell_two = result["fills"]
        self.assertEqual((buy["quantity"], sell_one["quantity"], sell_two["quantity"]), (5, -2, -3))
        self.assertEqual(buy["arrival_quote"]["quote"]["quote_id"], "a-arr-z")
        self.assertEqual(sell_one["decision_quote"]["status"], "mismatch")
        self.assertEqual(sell_one["arrival_quote"]["status"], "stale")
        self.assertEqual(sell_one["markouts"]["5000"]["quote"]["quote_id"], "b-long")

        winner = next(quote for quote in self.export["quotes"] if quote["quoteId"] == "a-arr-z")
        winner["priceTicks"] += 10
        changed = model(self.export)
        self.assertEqual(changed["execution_attribution"], {
            "decision_to_arrival_pnl": -60,
            "arrival_to_fill_pnl": 40,
            "unattributed_execution_pnl": 40,
            "covered_quantity": 5,
            "uncovered_quantity": 5,
        })
        for field in ("components", "recorded_pnl", "explained_pnl", "residual", "markouts"):
            self.assertEqual(changed[field], result[field])

    def test_workloads_are_bounded_and_cover_each_case_at_both_sizes(self):
        for rows in (1000, 10000):
            for coverage in ("complete", "mixed"):
                with self.subTest(rows=rows, coverage=coverage):
                    export = workload(rows, coverage)
                    ledger = convert(export)
                    self.assertEqual(len(ledger.splitlines()) - 1, rows)
                    self.assertLessEqual(len(ledger), 1_048_576)
                    result = model(export)
                    count = rows // 2
                    split = result["execution_attribution"]
                    markouts = result["markouts"]
                    shares = lambda group: tuple(group[key] for key in (
                        "covered_quantity", "missing_quantity", "stale_quantity"
                    ))
                    if coverage == "complete":
                        self.assertEqual(split["covered_quantity"], count)
                        self.assertEqual(split["uncovered_quantity"], 0)
                        for group in markouts.values():
                            self.assertEqual(shares(group), (count, 0, 0))
                    else:
                        self.assertEqual(split["covered_quantity"], count * 2 // 5)
                        self.assertEqual(split["uncovered_quantity"], count * 3 // 5)
                        self.assertEqual(shares(markouts["100"]), (count * 3 // 5, count * 2 // 5, 0))
                        self.assertEqual(shares(markouts["1000"]), (count * 2 // 5, count // 5, count * 2 // 5))
                        self.assertEqual(shares(markouts["5000"]), (count * 3 // 5, 0, count * 2 // 5))
                        fills = result["fills"]
                        self.assertEqual(fills[2]["decision_quote"], {"status": "missing", "quote": None})
                        self.assertEqual(fills[4]["decision_quote"]["status"], "stale")
                        self.assertEqual(fills[4]["arrival_quote"]["status"], "stale")
                        self.assertEqual(fills[6]["decision_quote"]["status"], "mismatch")
                        self.assertEqual(fills[6]["markouts"]["100"]["status"], "missing")

    def test_workload_residual_matches_hand_calculated_book_amount(self):
        # Each pair of instruments makes +56 cents on buys and -336 cents on sells.
        for rows, explained in ((1000, -14_000), (10000, -140_000)):
            for coverage, residual in (("complete", 0), ("mixed", 7)):
                with self.subTest(rows=rows, coverage=coverage):
                    result = model(workload(rows, coverage))
                    self.assertEqual(result["explained_pnl"], explained)
                    self.assertEqual(result["recorded_pnl"], explained + residual)
                    self.assertEqual(result["residual"], residual)

    def test_exact_match_rejects_booleans_for_integer_amounts(self):
        with self.assertRaisesRegex(AssertionError, "result.foo: expected int, got bool"):
            match({"foo": True}, {"foo": 1})

    def test_general_percentile_definition(self):
        self.assertEqual(timings([10, 1, 9, 2]), {"p50": 5.5, "p95": 10})
        self.assertEqual(timings(list(range(1, 21))), {"p50": 10.5, "p95": 19})


if __name__ == "__main__":
    unittest.main()