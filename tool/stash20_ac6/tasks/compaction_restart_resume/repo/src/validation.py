SUPPORTED_CURRENCIES = {"USD", "EUR"}


def validate_entry(entry: dict) -> bool:
    if "amount_cents" not in entry or "label" not in entry:
        raise ValueError("entry needs amount_cents and label")
    return True
