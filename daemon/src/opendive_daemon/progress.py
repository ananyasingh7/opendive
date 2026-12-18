"""Per-utterance desktop budget and feedback from consecutive observations."""

import re
from collections import Counter
from dataclasses import dataclass, field
from math import dist

from . import canvas

MAX_ACTIONS = 18
LOOP_COOLDOWN = 6  # actions a loop signal keeps a budget extension away
MAX_ROUNDS = 60
TURN_SECONDS = 180
RECOVERY = "Stop repeating this control; inspect the menu bar or try an alternative workflow. Change strategy or ask the user."


def budget_ceiling(text):
    if re.search(
        r"\b(?:build|draw|design|diagram|illustrate|clock|flowchart|presentation|chart|report|document|canvas|layout|map|globe)\b",
        text,
        re.IGNORECASE,
    ):
        return 54
    if re.search(r"\b(?:and|then|multiple|several|each)\b|[,;]\s", text, re.IGNORECASE):
        return 36
    return 18


def semantic(meta):
    # Stable across regenerated IDs, toolbar shifts and ordering changes.
    return (
        meta.display_id,
        meta.frontmost_app.name,
        meta.frontmost_app.window_title,
        frozenset((e.role, e.label, e.value) for e in meta.ax_elements if not e.secure),
    )


def signature(step, meta):
    tool, args = step
    if tool not in (
        "mouse_click",
        "type_text",
        "mouse_drag",
        "mouse_path",
        "ax_action",
        "menu_select",
        "key_press",
    ):
        return None
    key = getattr(args, "element_id", None)
    if e := canvas.target(meta, args):
        label = (e.label or "").casefold().strip()
        if (
            label
            and canvas.control(label)
            and (tool == "mouse_click" or getattr(args, "action", None) == "press")
        ):
            # A palette can be rebuilt with new IDs and a shifted anchor.
            return (
                "palette",
                meta.frontmost_app.bundle_id or meta.frontmost_app.name,
                label,
            )
        if label and tool == "mouse_click":
            return (tool, (e.role, e.label, tuple(e.bounds)), None, None)
    if key:
        return (
            tool,
            (e.role, e.label, tuple(e.bounds)) if e and e.label else key,
            getattr(args, "action", None),
            getattr(args, "value", None),
        )
    return (tool, repr(args.wire_args()))


def content(meta):
    return {
        (e.role, e.label, e.value)
        for e in meta.ax_elements
        if not e.secure
        and e.role
        in {
            "AXTextField",
            "AXTextArea",
            "AXStaticText",
            "AXImage",
            "AXLayoutItem",
            "AXRow",
            "AXCell",
            "AXHeading",
            "AXDateTimeArea",
        }
        and (e.label or e.value)
    }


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
    budget: int = MAX_ACTIONS
    ceiling: int = MAX_ACTIONS
    refused_count: int = 0
    history: list = field(default_factory=list)
    blocked: set = field(default_factory=set)
    failed_window: bool = False
    loop_at: int = -1000
    grant: str | None = None
    selection: bool = False
    palette_visits: list = field(default_factory=list)
    effects: int = 0
    seen_states: set = field(default_factory=set)
    milestones: set = field(default_factory=set)
    seen_content: set = field(default_factory=set)
    visual_edits: set = field(default_factory=set)

    def flag_loop(self):
        """Record a thrash signal. It blocks an extension only while it is recent."""
        self.failed_window = True
        self.loop_at = self.dispatched

    def checkpoint(self, frame, visual=False):
        """Each window needs new, still-visible content or a verified visual edit."""
        self.grant = None
        if (
            not frame
            or self.dispatched < self.budget
            or self.budget >= self.ceiling
            or self.focus_lost
            or self.dispatched - self.loop_at < LOOP_COOLDOWN
        ):
            return False
        if canvas.popover(frame[0]) or frame[0].roi:
            return False
        if self.milestones & content(frame[0]):
            self.grant = "persistent_ax_content"
        elif visual and self.visual_edits:
            self.grant = "verified_visual_edit"
        else:
            return False
        self.palette_visits.clear()
        self.budget = min(self.budget + MAX_ACTIONS, self.ceiling)
        self.milestones.clear()
        self.visual_edits.clear()
        self.effects = 0
        return True

    def track(self, steps, old, new, image_changed, images=None):
        if (
            self.ceiling > MAX_ACTIONS
            and old.frontmost_app == new.frontmost_app
            and steps
            and not old.roi
            and not new.roi
            and not canvas.popover(new)
            and not canvas.popover(old)
            and not any(canvas.palette_step(old, step) for step in steps)
        ):
            self.seen_content.update(content(old))
            added = content(new) - self.seen_content
            self.seen_content.update(added)
            if any(
                k
                in {
                    "type_text",
                    "mouse_click",
                    "ax_action",
                    "key_press",
                    "menu_select",
                    "mouse_path",
                    "mouse_drag",
                }
                for k, _ in steps
            ):
                self.milestones.update(added)
                if added:
                    self.palette_visits.clear()
            if image_changed and any(
                k in {"mouse_path", "mouse_drag", "type_text"}
                or (k == "ax_action" and a.action == "set_value")
                or (
                    k in {"menu_select", "ax_action", "mouse_click"}
                    and re.search(
                        r"\b(?:insert|add|place|create|draw|paste|duplicate)\b",
                        getattr(a, "reason", ""),
                        re.IGNORECASE,
                    )
                )
                for k, a in steps
            ):
                self.visual_edits.add(new.frame_id)
        sigs = tuple(s for step in steps if (s := signature(step, old)))
        if not sigs:
            return False
        # Count repeated palette selections even when hover/inspection or a
        # different popover layout interrupts the literal A-B-A sequence.
        for sig in sigs:
            if sig[0] == "palette":
                label = sig[-1]
                if label in canvas.SELECT:
                    self.selection = True
                elif canvas.PEN.fullmatch(label):
                    self.selection = False
                self.palette_visits.append(sig)
                self.palette_visits = self.palette_visits[-10:]
                if self.palette_visits.count(sig) >= 3 and (
                    len(self.palette_visits) >= 6
                    or self.palette_visits[-3:] == [sig] * 3
                ):
                    self.blocked.update(
                        s
                        for s in self.palette_visits
                        if self.palette_visits.count(s) >= 3
                    )
                    self.flag_loop()
                    return True
        before, after = semantic(old), semantic(new)
        if image_changed and self.ceiling > MAX_ACTIONS:
            state = (after, hash(images[1]) if images else None)
            if state not in self.seen_states:
                self.seen_states.add(state)
                self.effects += 1
        # A→B→A (and longer popover cycles) can change every JPEG and AX ID.
        # Require the same semantic transition and same inputs three times.
        if images and (
            not old.ax_elements
            or any(s[0] in ("mouse_path", "mouse_drag") for s in sigs)
        ):
            # Native canvases may expose no object state. Match a return to
            # the same rendered frame without retaining historical images.
            before = (before, hash(images[0]))
            after = (after, hash(images[1]))
        self.history.append((before, sigs, after))
        self.history = self.history[-12:]
        for width in range(1, 5):
            if (
                len(self.history) >= 3 * width
                and self.history[-width][0] == after
                and self.history[-3 * width : -2 * width]
                == self.history[-2 * width : -width]
                == self.history[-width:]
            ):
                self.blocked.update(self.history[-width][1])
                self.flag_loop()
                return True
        # Extra inspections and tool changes can interrupt an otherwise
        # identical palette cycle. Match the closing transition as well.
        if (
            before != after
            and self.history.count(self.history[-1]) >= 3
            and all(s[0] in ("mouse_click", "ax_action") for s in sigs)
        ):
            self.blocked.update(sigs)
            self.flag_loop()
            return True
        return False

    def would_repeat(self, steps, meta):
        return (
            self.blocked
            and meta
            and any(signature(step, meta) in self.blocked for step in steps)
        )

    completed: Counter = field(default_factory=Counter)
    pending: list = field(default_factory=list)
    unchanged_actions: list = field(default_factory=list)
    repeats: int = 0
    focus_lost: str = ""
    misses: int = 0
    consecutive_misses: int = 0
    refused: bool = False
    refused_streak: int = 0

    # Successful navigations survive wait, zoom, refocus and AX/window changes.
    # Never deduplicate arbitrary typing, clicks, failed actions or later turns.
    submitted: set[tuple[str, str]] = field(default_factory=set)
    typed_url: tuple[str, str] | None = None

    @property
    def off_target_limit(self):
        return self.misses >= 3 or (
            self.consecutive_misses >= 2 and self.refused_streak < 2
        )

    def miss(self):
        self.flag_loop()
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
            self.refused_streak += 1
            # A rejected suffix never ran. Preserve the cost of the native prefix.
            unexecuted = action_cost(steps[max(0, result.completed_count) :])
            self.refused_count += unexecuted
            self.dispatched = max(0, self.dispatched - unexecuted)
        elif any(k == "mouse_click" for k, _ in steps):
            self.refused_streak = 0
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
        cycle = self.track(
            steps, old, new, old_image != new_image, (old_image, new_image)
        )
        hints = []
        if old_image == new_image and any(k in canvas.STROKES for k, _ in steps):
            hints.append(canvas.SWITCH)
            self.blocked.update(
                sig
                for step in steps
                if step[0] in canvas.STROKES and (sig := signature(step, old))
            )
            self.flag_loop()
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
        if cycle or self.repeats >= 3:
            self.flag_loop()
            if self.repeats >= 3:
                self.blocked.update(
                    sig for step in steps if (sig := signature(step, old))
                )
            hints.append(RECOVERY)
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
            "menu_select": "selected a menu command",
            "ax_action": "used a native control",
            "mouse_path": "drew a path",
        }
        counts = " and ".join(
            f"{labels[tool]} " + ("once" if n == 1 else f"{n} times")
            for tool, n in self.completed.most_common(2)
        )
        return (
            f"Stopped at the {self.budget}-action limit{location}. "
            f"I {counts or 'received no successful action results'} but couldn't verify the result. Check the screen before continuing."
        )
