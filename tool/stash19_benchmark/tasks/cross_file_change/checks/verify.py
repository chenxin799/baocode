import json
import pathlib
import sys


def check(name: str, body):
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
    from src.formatting import format_money
    from src.orders import summarize_order
    from src.receipt import render_receipt

    def format_currency():
        got = format_money(1234, "€")
        return got == "€12.34", f"got {got!r}"

    def receipt_currency():
        text = render_receipt([("A", 100), ("B", 200)], 300, currency="¥")
        ok = (
            "A: ¥1.00" in text
            and "B: ¥2.00" in text
            and "Total: ¥3.00" in text
        )
        return ok, text

    def order_currency():
        got = summarize_order([("Mint", 100)], 100, currency="£")
        return "£1.00" in got, got

    def defaults():
        ok = (
            format_money(1234) == "$12.34"
            and "Total: $3.00" in render_receipt([("A", 100)], 300)
            and "Total: $2.00" in summarize_order([("A", 200)], 200)
        )
        return ok, ""

    checks = [
        check("format_money_currency", format_currency),
        check("render_receipt_currency", receipt_currency),
        check("summarize_order_currency", order_currency),
        check("defaults_preserved", defaults),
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
