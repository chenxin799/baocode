import unittest

from src.loader import load_config


class LoaderTests(unittest.TestCase):
    def test_defaults(self):
        config = load_config({})
        self.assertEqual(config["host"], "localhost")
        self.assertEqual(config["port"], 8080)
        self.assertIs(config["debug"], False)
        self.assertEqual(config["name"], "service")
        self.assertEqual(config["timeout"], 30)

    def test_env_overrides(self):
        config = load_config(
            {
                "APP_PORT": "9090",
                "APP_DEBUG": "true",
                "APP_TIMEOUT": "45",
                "APP_NAME": "api",
                "OTHER_PORT": "1",
            }
        )
        self.assertEqual(config["port"], 9090)
        self.assertIs(config["debug"], True)
        self.assertEqual(config["timeout"], 45)
        self.assertEqual(config["name"], "api")
        self.assertNotIn("other_port", config)


if __name__ == "__main__":
    unittest.main()
