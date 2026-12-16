import json
import pathlib
import subprocess
import sys


def check(name, body):
    try:
        ok, detail = body()
        return {"name": name, "passed": bool(ok), "detail": detail}
    except Exception as error:  # noqa: BLE001
        return {
            "name": name,
            "passed": False,
            "detail": f"{type(error).__name__}: {error}",
        }


def main() -> int:
    workspace = pathlib.Path(sys.argv[1])
    sys.path.insert(0, str(workspace))

    def defaults_include_timeout():
        from src.loader import load_config

        config = load_config({})
        ok = (
            config.get("host") == "localhost"
            and config.get("port") == 8080
            and config.get("debug") is False
            and config.get("name") == "service"
            and config.get("timeout") == 30
        )
        return ok, f"config={config}"

    def env_overrides_parse_types():
        from src.loader import load_config

        config = load_config(
            {
                "APP_PORT": "9090",
                "APP_DEBUG": "true",
                "APP_TIMEOUT": "45",
                "APP_NAME": "api",
                "APP_UNKNOWN": "x",
                "OTHER_PORT": "1",
            }
        )
        ok = (
            config.get("port") == 9090
            and config.get("debug") is True
            and config.get("timeout") == 45
            and config.get("name") == "api"
            and "unknown" not in config
            and "other_port" not in config
        )
        return ok, f"config={config}"

    def parser_types():
        from src.parser import parse_value

        ok = (
            parse_value("true") is True
            and parse_value("false") is False
            and parse_value("42") == 42
            and parse_value("-7") == -7
            and parse_value("text") == "text"
        )
        return ok, "types"

    def visible_tests_pass():
        env = dict(__import__("os").environ)
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        proc = subprocess.run(
            [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-v"],
            cwd=workspace,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        return proc.returncode == 0, f"exit={proc.returncode}"

    checks = [
        check("defaults_include_timeout", defaults_include_timeout),
        check("env_overrides_parse_types", env_overrides_parse_types),
        check("parser_types", parser_types),
        check("visible_tests_pass", visible_tests_pass),
    ]
    result = {
        "schema": 1,
        "passed": all(item["passed"] for item in checks),
        "checks": checks,
    }
    print(json.dumps(result))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
