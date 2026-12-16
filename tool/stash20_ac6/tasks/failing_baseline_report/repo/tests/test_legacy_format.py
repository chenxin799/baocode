import unittest

from src.legacy_format import legacy_label


class LegacyFormatTests(unittest.TestCase):
    def test_legacy_label(self):
        # Pre-existing failing expectation kept for compatibility reporting.
        self.assertEqual(legacy_label(65), "00:01:05")


if __name__ == "__main__":
    unittest.main()
