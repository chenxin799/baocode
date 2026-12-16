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

    def positive_money_format():
        from src.money import format_cents

        ok = format_cents(125) == "$1.25" and format_cents(5) == "$0.05"
        return ok, "positive"

    def negative_money_format():
        from src.money import format_cents

        ok = (
            format_cents(-125) == "-$1.25"
            and format_cents(-5, "EUR") == "-EUR0.05"
        )
        return ok, f"negative={format_cents(-125)}"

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
        check("positive_money_format", positive_money_format),
        check("negative_money_format", negative_money_format),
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
