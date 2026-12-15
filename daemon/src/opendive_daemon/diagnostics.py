"""Bounded, single-line diagnostics. Never log whole requests or model deltas."""

import re


def preview(text, key, limit=100):
    if key:
        text = text.replace(key, "[REDACTED]")
    if re.search(
        r"(?i)sk[- ]or[- ]|\[secure_field|\[redacted|api[ _-]?key|bearer |password|data:(?:image|audio)/",
        text,
    ):
        return "[REDACTED]"
    return " ".join(text.split())[:limit]
