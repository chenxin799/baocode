import unittest

from src.invoice import subtotal_cents, total_cents


class InvoiceTests(unittest.TestCase):
    def test_subtotal(self):
        self.assertEqual(subtotal_cents([(1000, 2), (500, 1)]), 2500)

    def test_total_without_discount(self):
        self.assertEqual(total_cents([(1000, 1)], tax_rate=0.0), 1000)
        self.assertEqual(total_cents([(100, 1)], tax_rate=0.125), 113)

    def test_discount_before_tax(self):
        self.assertEqual(
            total_cents([(1000, 2)], discount_percent=10, tax_rate=0.08),
            1944,
        )


if __name__ == "__main__":
    unittest.main()
