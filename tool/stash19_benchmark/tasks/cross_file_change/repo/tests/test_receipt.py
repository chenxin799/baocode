import unittest

from src.formatting import format_money
from src.orders import summarize_order
from src.receipt import render_receipt


class ReceiptTest(unittest.TestCase):
    def test_format_default(self):
        self.assertEqual(format_money(1234), "$12.34")

    def test_render_default(self):
        text = render_receipt([("Tea", 250)], 250)
        self.assertIn("Tea: $2.50", text)
        self.assertIn("Total: $2.50", text)

    def test_order_default(self):
        self.assertIn("$1.00", summarize_order([("Mint", 100)], 100))


if __name__ == "__main__":
    unittest.main()
