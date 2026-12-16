import re


def parse_duration(text: str) -> int:
    match = re.fullmatch(r"(\d+)h(\d+)m", text)
    if match:
        return int(match.group(1)) * 60 + int(match.group(2))
    match = re.fullmatch(r"(\d+)s", text)
    if match:
        return int(match.group(1)) // 60
    raise ValueError(f"invalid duration: {text}")
