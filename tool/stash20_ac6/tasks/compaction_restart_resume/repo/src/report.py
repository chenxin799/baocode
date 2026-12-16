from .ledger import apply_fee


def statement_total(entries: list[dict]) -> int:
    total = 0
    for entry in entries:
        amount = entry["amount_cents"]
        if amount > 0:
            total += amount
    return total


def format_statement(entries: list[dict]) -> str:
    lines = []
    for entry in entries:
        amount = entry["amount_cents"]
        if amount > 0:
            lines.append(f"{entry['label']}: {amount}")
    lines.append(f"Total: {statement_total(entries)}")
    return "\n".join(lines)
