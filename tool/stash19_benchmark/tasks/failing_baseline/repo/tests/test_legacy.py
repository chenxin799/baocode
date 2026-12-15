import unittest

from src.legacy import legacy_label


class LegacyTest(unittest.TestCase):
    def test_legacy_label(self):
        self.assertEqual(legacy_label("abc"), "ABC!")


if __name__ == "__main__":
    unittest.main()
