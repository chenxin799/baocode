from .formatting import format_money


def render_receipt(lines: list[tuple[str, int]], total_cents: int) -> str:
    out = [f"{name}: {format_money(cents)}" for name, cents in lines]
    out.append(f"Total: {format_money(total_cents)}")
    return "\n".join(out)
