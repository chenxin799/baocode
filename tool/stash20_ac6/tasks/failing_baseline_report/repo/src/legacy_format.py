def format_legacy(seconds: int) -> str:
    return f"{seconds // 60}m {seconds % 60}s"


def legacy_label(seconds: int) -> str:
    return format_legacy(seconds).upper()
