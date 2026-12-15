"""Per-utterance desktop budget and feedback from consecutive observations."""

import re
from collections import Counter
from dataclasses import dataclass, field
from math import dist

MAX_ACTIONS = 18


def action_cost(steps):
    # Swift expands repeat inside key_press. Don't allow it to bypass the cap.
    return sum(getattr(args, "repeat", 1) for _, args in steps)


def similar(a, b):
    if not a or not b or a[0] != b[0]:
        return False
    tool, left = a
    right = b[1]
    if tool == "type_text":
        return left.text.strip().casefold() == right.text.strip().casefold()
    if tool == "mouse_click":
        if left.element_id or right.element_id:
            return left.element_id == right.element_id
        return dist((left.x, left.y), (right.x, right.y)) <= 25
    return False


@dataclass
class Progress:
    dispatched: int = 0
    completed: Counter = field(default_factory=Counter)
    pending: list = field(default_factory=list)
    unchanged_actions: list = field(default_factory=list)
    repeats: int = 0
    focus_lost: str = ""
    misses: int = 0
    consecutive_misses: int = 0
    refused: bool = False

    # Successful navigations survive wait, zoom, refocus and AX/window changes.
    # Never deduplicate arbitrary typing, clicks, failed actions or later turns.
    submitted: set[tuple[str, str]] = field(default_factory=set)
    typed_url: tuple[str, str] | None = None

    @property
    def off_target_limit(self):
        return self.consecutive_misses >= 2 or self.misses >= 3

    def miss(self):
        self.misses += 1
        self.consecutive_misses += 1

    def navigation(self, steps, app, *, commit=False):
        submitted = self.submitted.copy()
        pending = self.typed_url
        for tool, args in steps:
            if tool == "wait":
                continue
            if tool == "type_text" and re.fullmatch(
                r"https?://[^\s]+", args.text.strip(), re.IGNORECASE
            ):
                pending = (app, args.text.strip())
                if not args.submit:
                    continue
            elif not (
                pending
                and pending[0] == app
                and tool == "key_press"
                and args.keys in (["return"], ["enter"])
            ):
                pending = None
                continue
            if pending in submitted:
                return "URL already submitted this turn. Check the current page, finish if visible, or report the blocker. Do not resubmit."
            submitted.add(pending)
            pending = None
        if commit:
            self.typed_url = pending
            self.submitted = submitted

    def dispatch(self, steps):
        self.dispatched += action_cost(steps)

    def acknowledge(self, steps, result, app=""):
        if (result.error or "").strip().startswith("off_target:"):
            self.miss()
            self.refused = True
        count = (
            len(steps)
            if result.status == "ok" and not result.error
            else max(0, result.completed_count)
        )
        self.navigation(steps[:count], app, commit=True)
        for tool, args in steps[:count]:
            self.completed[tool] += getattr(args, "repeat", 1)
        self.pending.extend(steps[:count])

    def observe(self, before, after):
        steps, self.pending = self.pending, []
        refused, self.refused = self.refused, False
        if not before or not after or (not steps and not refused):
            return ""
        old, old_image = before
        new, new_image = after
        app = new.frontmost_app.name
        target = self.focus_lost or old.frontmost_app.name
        clicked = False
        for tool, args in steps:
            if tool == "focus_app":
                target, clicked = args.app_name, False
            elif tool == "mouse_click":
                clicked = True
        if clicked and target and app and app.casefold() != target.casefold():
            self.focus_lost = target
            if not refused:
                self.miss()
        elif app and app.casefold() == target.casefold():
            self.focus_lost = ""
            # Recovery actions such as focus_app don't break a streak.
            if clicked and not refused:
                self.consecutive_misses = 0
        unchanged = (
            old.display_id == new.display_id
            and old.frontmost_app == new.frontmost_app
            and old.ax_elements == new.ax_elements
            and (old_image == new_image or bool(new.ax_elements))
        )
        # Include repeated click/type pairs, even when interleaved or batched.
        self.repeats = 0
        if unchanged:
            self.unchanged_actions.extend(steps)
            for step in steps:
                count = sum(similar(step, prev) for prev in self.unchanged_actions)
                self.repeats = max(self.repeats, count)
        else:
            self.unchanged_actions.clear()
        hints = []
        if refused or self.focus_lost:
            what = (
                "Off-target click refused."
                if refused
                else f"Your click landed outside {self.focus_lost} on {app}."
            )
            hints.append(
                f"{what} Refocus {self.focus_lost or target} with focus_app if needed. "
                "Use a visible AX ID or normalized 0..1000 coordinates, never pixels."
            )
        if self.repeats >= 3:
            hints.append(
                f"{self.repeats} similar actions produced no visible UI change. "
                "Change strategy. Use a different AX element or keyboard shortcut, or ask the user. Do not repeat."
            )
        return " ".join(hints)

    def delta(self, before, after):
        if not before or not after:
            return ""
        old, new = before[0], after[0]
        a, b = old.frontmost_app, new.frontmost_app
        left = {e.id: e for e in old.ax_elements}
        right = {e.id: e for e in new.ax_elements}
        changed = sum(left[k] != right[k] for k in left.keys() & right.keys())
        return (
            f"Window {a.name} {a.window_title[:80]!r} → {b.name} {b.window_title[:80]!r}. "
            f"Image {'unchanged' if before[1] == after[1] else 'changed'}. AX +{len(right.keys() - left.keys())} -{len(left.keys() - right.keys())} changed {changed}."
        )

    def summary(self, frame):
        location = f" in {frame[0].frontmost_app.name[:50]}" if frame else ""
        labels = {
            "mouse_click": "clicked",
            "type_text": "entered text",
            "key_press": "pressed keys",
            "focus_app": "requested app focus",
            "wait": "waited",
            "scroll": "scrolled",
            "mouse_move": "moved the pointer",
            "mouse_drag": "dragged",
        }
        counts = " and ".join(
            f"{labels[tool]} " + ("once" if n == 1 else f"{n} times")
            for tool, n in self.completed.most_common(2)
        )
        return (
            f"Stopped at the {MAX_ACTIONS}-action limit{location}. "
            f"I {counts or 'received no successful action results'} but couldn't verify the result."
        )
