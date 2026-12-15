"""Bounded, single-line diagnostics. Never log whole requests or model deltas."""

import re


def preview(text, key, limit=100):
    for secret in key if isinstance(key, tuple) else (key,):
        if secret:
            text = text.replace(secret, "[REDACTED]")
    if re.search(
        r"(?i)sk[- ]or[- ]|\[secure_field|\[redacted|api[ _-]?key|authorization|bearer\s|password|data:(?:image|audio)/",
        text,
    ):
        return "[REDACTED]"
    return " ".join(text.split())[:limit]
