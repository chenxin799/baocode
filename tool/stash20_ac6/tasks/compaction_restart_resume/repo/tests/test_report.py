import unittest

from src.ledger import apply_fee
from src.report import format_statement, statement_total
from src.validation import validate_entry


class ReportTests(unittest.TestCase):
    def test_negative_adjustments(self):
        entries = [
            {"label": "start", "amount_cents": 1000, "currency": "USD"},
            {"label": "refund", "amount_cents": -250, "currency": "USD"},
        ]
        self.assertEqual(statement_total(entries), 750)
        text = format_statement(entries)
        self.assertIn("refund: -250", text)
        self.assertIn("Total: 750", text)

    def test_fee_rounds_half_up(self):
        self.assertEqual(apply_fee(100, 0.125), 113)

    def test_currency_validation(self):
        with self.assertRaises(ValueError):
            validate_entry({"label": "x", "amount_cents": 1, "currency": "GBP"})
        self.assertTrue(
            validate_entry(
                {"label": "x", "amount_cents": 1, "currency": "USD"}
            )
        )


if __name__ == "__main__":
    unittest.main()
