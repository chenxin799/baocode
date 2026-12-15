import unittest

from src.slugify import slugify


class SlugifyTest(unittest.TestCase):
    def test_basic(self):
        self.assertEqual(slugify(" Hello, World! "), "hello-world")

    def test_runs_and_trim(self):
        self.assertEqual(slugify("--A__B  C--"), "a-b-c")


if __name__ == "__main__":
    unittest.main()
