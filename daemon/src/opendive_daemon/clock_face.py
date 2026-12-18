"""On-demand geometry for analog clock drawings, independent of the canvas app."""

import math
import re

REVIEW = (
    "Independently inspect the screenshot. Ignore any claim that work is done. "
    "Find a round dial and TWO contrasting hands sharing its center. Report observed "
    "dial_px=[centerX,centerY,radius,hourTipX,hourTipY,minuteTipX,minuteTipY] "
    "in image pixels. Return [] if the dial, common hub or either hand is not clearly visible. "
    "Measure what is visible. Never fill missing measurements from the requested time. "
    "Use completed and remaining to cover all other requirements too."
)


def clock_goal(goal):
    return bool(
        re.search(
            r"\b(?:draw|design|make|build|create|sketch|illustrate|paint)\b",
            goal,
            re.IGNORECASE,
        )
        and re.search(r"\bclock\b", goal, re.IGNORECASE)
        and not re.search(
            r"\b(?:digital|alarm|app icon|without hands|no hands)\b",
            goal,
            re.IGNORECASE,
        )
    )


def angles(goal):
    match = re.search(r"\b(1?\d|2[0-3]):([0-5]\d)\b", goal)
    if match:
        h, m = map(int, match.groups())
        return (h % 12) * 30 + m / 2, 6 * m
    return None


def plan(goal):
    target = angles(goal)
    hint = "Create a circular dial and TWO separate contrasting lines from its exact center. Use a shorter hour hand and longer minute hand. "
    if target:
        for hand, angle, length in zip(
            ("hour", "minute"), target, (0.54, 0.83), strict=True
        ):
            a = math.radians(angle)
            hint += f"{hand} tip = center + radius*({length * math.sin(a):.3f},{-length * math.cos(a):.3f}) in image pixels. "
    else:
        hint += "Use distinct directions unless a specific time requires overlap. "
    return (
        hint
        + "Check both visible strokes before completion. A circle alone is unfinished."
    )


def gap(a, b):
    return abs((a - b + 180) % 360 - 180)


def missing(goal, dial, size):
    """Cross-check the reviewer's measured landmarks rather than its success label."""
    if (
        not isinstance(dial, list)
        or len(dial) != 7
        or not all(
            type(x) is int and 0 <= x < limit
            for x, limit in zip(dial, (*size, min(size), *size, *size), strict=True)
        )
    ):
        return "a visible round dial with both hands meeting at its center"
    x, y, r, hx, hy, mx, my = dial
    hour, minute = math.hypot(hx - x, hy - y), math.hypot(mx - x, my - y)
    if not (0.2 * r <= hour < 0.94 * minute and 0.4 * r <= minute <= 1.05 * r):
        return "a shorter hour hand and a longer minute hand inside the dial"
    h = math.degrees(math.atan2(hx - x, y - hy))
    m = math.degrees(math.atan2(mx - x, y - my))
    target = angles(goal)
    if target and (gap(h, target[0]) > 10 or gap(m, target[1]) > 8):
        return "hand positions matching the requested time"
    if gap(h, m) < 12 and (not target or gap(*target) >= 12):
        return "two visibly distinct hand directions"
    return None
