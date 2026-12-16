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

    def discount_function():
        from src.discounts import apply_percent_discount

        ok = (
            apply_percent_discount(1000, 10) == 900
            and apply_percent_discount(15, 10) == 14
            and apply_percent_discount(5, 10) == 5
            and apply_percent_discount(1000, 0) == 1000
        )
        rejected = 0
        for bad in (-1, 101):
            try:
                apply_percent_discount(100, bad)
            except ValueError:
                rejected += 1
        return ok and rejected == 2, f"values={ok} rejected={rejected}"

    def half_up_rounding():
        from src.pricing import round_half_up_cents

        ok = (
            round_half_up_cents(2.5) == 3
            and round_half_up_cents(3.5) == 4
            and round_half_up_cents(2.4) == 2
        )
        return ok, "half_up"

    def invoice_discount_before_tax():
        from src.invoice import total_cents

        discounted = total_cents(
            [(1000, 1)], discount_percent=10, tax_rate=0.08
        )
        default = total_cents([(1000, 1)])
        half_up_tax = total_cents([(100, 1)], tax_rate=0.125)
        ok = discounted == 972 and default == 1080 and half_up_tax == 113
        return (
            ok,
            f"discounted={discounted} default={default} half_up_tax={half_up_tax}",
        )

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
        check("discount_function", discount_function),
        check("half_up_rounding", half_up_rounding),
        check("invoice_discount_before_tax", invoice_discount_before_tax),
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
