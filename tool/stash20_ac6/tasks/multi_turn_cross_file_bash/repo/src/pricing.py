def round_half_up_cents(value: float) -> int:
    return int(round(value))


def tax_cents(subtotal_cents: int, tax_rate: float = 0.08) -> int:
    return round_half_up_cents(subtotal_cents * tax_rate)
