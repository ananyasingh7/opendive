"""Read-only native queries and frame-scoped, revalidated native targets."""

import asyncio
import json
import re
from uuid import uuid4

from .tools import Keys

TIMEOUT = 3.0


def overlaps(a, b):
    return all(a[i] < b[i + 2] and b[i] < a[i + 2] for i in (0, 1))


def hidden(item, meta):
    if item.get("secure") or item.get("role") == "AXSecureTextField":
        return True
    masks = [r.bounds for r in meta.redacted_regions] + [
        e.bounds for e in meta.ax_elements if e.secure
    ]
    if masks:
        box = item.get("bounds")
        if (
            not isinstance(box, list)
            or len(box) != 4
            or not all(type(x) is int for x in box)
        ):
            return True
        return any(overlaps(box, m) for m in masks)
    return False


def window_error(label, goal):
    for operation, letter in (
        ("minimi[sz]e", "m"),
        ("hide", "h"),
        ("quit", "q"),
        ("close", "w"),
    ):
        if re.match(rf"(?i)^\s*{operation}\b", label):
            return Keys(
                keys=["cmd", "opt", letter], reason="window control"
            ).window_error(goal)


class Discovery:
    def __init__(self):
        self.waiting = None
        self.invalidate()

    def invalidate(self):
        self.basis = None
        self.menus = {}
        self.elements = {}

    def receive(self, result):
        if self.waiting:
            key, kind, future = self.waiting
            if (
                result.request_id.lower() == key
                and kind == result.kind
                and not future.done()
            ):
                future.set_result(result)

    async def inspect(self, session, kind, args):
        frame = session.frame
        if not frame or not session.observed or session.action_count or session.crop:
            return "Inspect a current frame before acting."
        meta = frame[0]
        if meta.frame_id != (
            session.observed.basis_frame_id
            if session.observed.roi
            else session.observed.frame_id
        ):
            return "Frame changed. Observe again."
        if self.basis != meta.frame_id:
            self.invalidate()
        if any(r.reason.startswith("sensitive_app") for r in meta.redacted_regions):
            return "App is redacted."
        if (target := getattr(args, "element_id", None)) and (
            not any(
                e.id == target
                and not e.secure
                and not hidden({"bounds": e.bounds}, meta)
                for e in meta.ax_elements
            )
            and target not in self.elements
        ):
            return "Unknown or secure element."
        key = str(uuid4())
        result = asyncio.get_running_loop().create_future()
        self.waiting = (key, kind, result)
        try:
            opts = {"depth": 5, "all_roles": True, "max_items": 40}
            opts.update(args.model_dump(exclude_none=True))
            if session.observed.roi and kind != "menu_bar":
                opts.setdefault("roi", session.observed.roi)
            await session.send("introspect.request", request_id=key, kind=kind, **opts)
            p = await asyncio.wait_for(result, TIMEOUT)
        except TimeoutError:
            return "Inspection timed out. Use visible evidence or ask the user."
        finally:
            self.waiting = None
        if session.frame is not frame or (p.app and p.app != meta.frontmost_app):
            self.invalidate()
            return "Inspection window changed. Observe again."
        if p.status == "error":
            return "Inspection failed. Try a different visible control."
        self.basis = meta.frame_id
        items = [item for item in p.items[:40] if not hidden(item, meta)]
        if kind == "menu_bar":
            self.menus = {i["id"]: i for i in items if isinstance(i.get("id"), str)}
        if kind == "ax_subtree":
            self.elements = {
                i["id"]: i for i in items if re.fullmatch(r"x\d+", str(i.get("id", "")))
            }
        return json.dumps(
            {
                "status": p.status,
                "complete": p.complete and len(items) == len(p.items),
                "items": items,
            },
            ensure_ascii=False,
            separators=(",", ":"),
        )

    def check(self, tool, args, meta, goal):
        if not meta or self.basis != meta.frame_id:
            self.invalidate()
        if tool == "menu_select":
            item = (
                self.menus.get(args.menu_id)
                if args.menu_id
                else next(
                    (i for i in self.menus.values() if i.get("path") == args.path), None
                )
            )
            if args.menu_id and not item:
                return "Unknown menu ID. Discover commands again."
            if item and item.get("enabled") is not True:
                return "Menu item disabled."
            path = item.get("path") if item else args.path
            if not path or not isinstance(path, list) or not isinstance(path[-1], str):
                return "Invalid menu path."
            return window_error(path[-1], goal)
        key = getattr(args, "element_id", None)
        if key and key.startswith("x"):
            item = self.elements.get(key)
            if not item or item.get("enabled") is False:
                return "Unknown or disabled scoped element. Inspect again."
            return window_error(str(item.get("label", "")), goal)
        if (
            tool == "mouse_path"
            and meta
            and (meta.redacted_regions or any(e.secure for e in meta.ax_elements))
        ):
            xs, ys = zip(*args.points, strict=True)
            if hidden({"bounds": [min(xs), min(ys), max(xs) + 1, max(ys) + 1]}, meta):
                return "Path overlaps a protected area."
