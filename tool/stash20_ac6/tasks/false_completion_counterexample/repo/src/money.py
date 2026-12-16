def format_cents(cents: int, currency: str = "$") -> str:
    sign = "-" if cents < 0 else ""
    whole, frac = divmod(abs(cents), 100)
    return f"{currency}{sign}{whole}.{frac:02d}"
