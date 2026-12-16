from .defaults import DEFAULTS
from .parser import parse_value


def load_config(env: dict | None = None) -> dict:
    config = dict(DEFAULTS)
    for key, raw in (env or {}).items():
        if not key.startswith("APP_"):
            continue
        name = key[4:]
        if name in config:
            config[name] = parse_value(raw)
    return config
