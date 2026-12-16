import unittest

from src.settings import normalize_settings


class SettingsTests(unittest.TestCase):
    def test_copies(self):
        value = {"b": 2, "a": 1}
        self.assertEqual(normalize_settings(value), {"b": 2, "a": 1})


if __name__ == "__main__":
    unittest.main()
