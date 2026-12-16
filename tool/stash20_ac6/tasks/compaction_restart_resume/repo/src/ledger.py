def apply_fee(amount_cents: int, rate: float) -> int:
    return int(amount_cents * (1 + rate))
