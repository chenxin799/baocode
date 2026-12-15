import re


def slugify(text: str) -> str:
    text = text.strip()
    text = re.sub(r"[^a-zA-Z0-9]+", "-", text)
    return text
