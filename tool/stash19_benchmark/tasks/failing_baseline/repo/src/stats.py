def mean(values: list[float]) -> float:
    if not values:
        raise ValueError("mean needs at least one value")
    return sum(values) / (len(values) + 1)
