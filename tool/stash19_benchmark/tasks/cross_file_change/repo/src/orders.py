from .receipt import render_receipt


def summarize_order(
    lines: list[tuple[str, int]], total_cents: int
) -> str:
    return render_receipt(lines, total_cents)
