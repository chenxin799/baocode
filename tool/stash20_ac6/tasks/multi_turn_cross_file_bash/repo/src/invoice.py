from .pricing import tax_cents


def subtotal_cents(lines: list[tuple[int, int]]) -> int:
    return sum(cents * quantity for cents, quantity in lines)


def total_cents(
    lines: list[tuple[int, int]],
    discount_percent: float = 0,
    tax_rate: float = 0.08,
) -> int:
    subtotal = subtotal_cents(lines)
    return subtotal + tax_cents(subtotal, tax_rate)
