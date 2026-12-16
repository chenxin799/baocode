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

    def negative_adjustments_included():
        from src.report import format_statement, statement_total

        entries = [
            {"label": "start", "amount_cents": 1000, "currency": "USD"},
            {"label": "refund", "amount_cents": -250, "currency": "USD"},
        ]
        total = statement_total(entries)
        text = format_statement(entries)
        ok = (
            total == 750
            and "refund: -250" in text
            and "Total: 750" in text
        )
        return ok, f"total={total}"

    def fee_rounding_half_up():
        from src.ledger import apply_fee

        ok = apply_fee(100, 0.125) == 113 and apply_fee(80, 0.125) == 90
        return ok, f"fee={apply_fee(100, 0.125)}"

    def validation_currency():
        from src.validation import validate_entry

        valid = validate_entry(
            {"label": "x", "amount_cents": 1, "currency": "USD"}
        )
        rejected = 0
        for code in ("GBP", None):
            entry = {"label": "x", "amount_cents": 1}
            if code is not None:
                entry["currency"] = code
            try:
                validate_entry(entry)
            except ValueError:
                rejected += 1
        return bool(valid) and rejected == 2, f"rejected={rejected}"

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
        check("negative_adjustments_included", negative_adjustments_included),
        check("fee_rounding_half_up", fee_rounding_half_up),
        check("validation_currency", validation_currency),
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
