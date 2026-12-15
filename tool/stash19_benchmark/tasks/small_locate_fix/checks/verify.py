import json
import pathlib
import sys


def main() -> int:
    workspace = pathlib.Path(sys.argv[1])
    checks = []
    sys.path.insert(0, str(workspace))
    try:
        from src.slugify import slugify

        cases = [
            (" Hello, World! ", "hello-world"),
            ("A__B--C", "a-b-c"),
            ("already-ok", "already-ok"),
            ("---Trim---", "trim"),
            ("Mixed 123 Case", "mixed-123-case"),
        ]
        failures = []
        for raw, expected in cases:
            try:
                got = slugify(raw)
            except Exception as error:  # noqa: BLE001
                got = f"<error: {type(error).__name__}: {error}>"
            if got != expected:
                failures.append(
                    {"input": raw, "expected": expected, "got": got}
                )
        checks.append(
            {
                "name": "slugify_cases",
                "passed": not failures,
                "detail": json.dumps(failures) if failures else "",
            }
        )
    except Exception as error:  # noqa: BLE001
        checks.append(
            {
                "name": "slugify_cases",
                "passed": False,
                "detail": f"{type(error).__name__}: {error}",
            }
        )
    result = {
        "schema": 1,
        "passed": all(check["passed"] for check in checks),
        "checks": checks,
    }
    print(json.dumps(result))
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
