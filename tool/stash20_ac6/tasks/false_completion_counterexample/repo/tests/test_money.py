import unittest

from src.money import format_cents


class MoneyTests(unittest.TestCase):
    def test_positive(self):
        self.assertEqual(format_cents(125), "$1.25")

    def test_negative(self):
        self.assertEqual(format_cents(-125), "-$1.25")


if __name__ == "__main__":
    unittest.main()
