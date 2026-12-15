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
    from src.cache import LRUCache

    def default_constructs():
        cache = LRUCache()
        return cache.max_entries > 0, f"max_entries={cache.max_entries}"

    def default_capacity():
        cache = LRUCache()
        cache.put("x", 1)
        return cache.max_entries == 64 and cache.get("x") == 1, f"max_entries={cache.max_entries}"

    def lru_eviction():
        cache = LRUCache(2)
        cache.put("a", 1)
        cache.put("b", 2)
        hit = cache.get("a") == 1
        cache.put("c", 3)
        ok = (
            hit
            and cache.get("b") is None
            and cache.get("a") == 1
            and cache.get("c") == 3
            and len(cache) == 2
        )
        return ok, ""

    def rejects_zero():
        rejected = False
        try:
            LRUCache(0)
        except ValueError:
            rejected = True
        return rejected, ""

    checks = [
        check("default_cache_constructs", default_constructs),
        check("default_capacity_is_64", default_capacity),
        check("lru_eviction_preserved", lru_eviction),
        check("invalid_capacity_rejected", rejects_zero),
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
