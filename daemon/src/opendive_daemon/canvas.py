"""Drawing controls and transient surfaces inferred from the current AX snapshot."""

import re

GUIDANCE = (
    "Prefer native Line/Shape for straight hands, spokes, arrows and connectors. "
    "Separate palette, tool and color changes from strokes. Close popovers with Escape or the toggle before dragging or task_complete. "
    "For freehand verify Pen is active, Selection is off, and the start is unobstructed. "
    "Check each insertion or stroke on a fresh image. No mark? Switch tool or insert a native Line immediately."
)
CLOSE = "Close the open palette or popover with Escape or its toggle, then inspect a fresh frame."
SEPARATE = "Separate tool/color changes and strokes. Inspect a fresh frame before the next canvas input."
SWITCH = "No visible mark. Stop repeating the stroke. Check the active pen or insert a native Line."
STROKES = {"mouse_drag", "mouse_path"}
SWATCH = re.compile(r"^(?:rgba?\b|#[0-9a-f]{6,8}$)", re.IGNORECASE)
CONTROL = re.compile(
    r"\b(?:colou?r|palette|swatch|inspector|drawing tools?|selection tool|pen|pencil|monoline|marker|brush|ink|fill|eraser)\b",
    re.IGNORECASE,
)
PEN = re.compile(r"^(?:pen|pencil|monoline|marker|brush)(?: tool)?$", re.IGNORECASE)
SELECT = {"selection tool", "select tool", "selection", "select objects"}


def popover(meta):
    # Some pickers expose only a flat table of color buttons, no AXPopover.
    if not meta:
        return False
    colors = 0
    for e in meta.ax_elements:
        if e.role in ("AXPopover", "AXMenu", "AXColorPanel"):
            return True
        if e.role == "AXButton" and SWATCH.match(e.label or ""):
            colors += 1
            if colors >= 4:
                return True
    return False


def at_point(meta, x, y):
    if meta is None or x is None or y is None:
        return None
    return min(
        (
            e
            for e in meta.ax_elements
            if not e.secure
            and e.bounds[0] <= x <= e.bounds[2]
            and e.bounds[1] <= y <= e.bounds[3]
            and e.role
            in {
                "AXButton",
                "AXCheckBox",
                "AXRadioButton",
                "AXColorWell",
                "AXMenuButton",
                "AXPopUpButton",
                "AXMenuItem",
            }
        ),
        key=lambda e: (e.bounds[2] - e.bounds[0]) * (e.bounds[3] - e.bounds[1]),
        default=None,
    )


def target(meta, args):
    if not meta:
        return None
    if key := getattr(args, "element_id", None):
        return next((e for e in meta.ax_elements if e.id == key and not e.secure), None)
    return at_point(meta, getattr(args, "x", None), getattr(args, "y", None))


def control(label):
    return bool(CONTROL.search(label) or SWATCH.match(label))


def palette_step(meta, step):
    tool, args = step
    if tool not in ("mouse_click", "ax_action"):
        return False
    e = target(meta, args)
    return control(e.label or "") if e else control(getattr(args, "reason", ""))


def guard(steps, pending, meta, precision, selection):
    """A streamed prefix may have already run. Its suffix still needs a fresh view."""
    combined = pending + steps if pending else steps
    if (
        precision
        and len(combined) > 1
        and any(
            k in ("mouse_click", "ax_action", "menu_select")
            and re.search(
                r"\b(?:insert|place|add|create|duplicate)\b.*\b(?:shape|circle|rectangle|line|connector|arrow|hand|spoke|text box)\b",
                getattr(a, "reason", ""),
                re.IGNORECASE,
            )
            for k, a in combined
        )
    ):
        return (
            "Insert one component at a time. Inspect a fresh frame before continuing."
        )
    if not any(k in STROKES for k, _ in combined):
        return None
    if len(combined) > 1 and (
        any(palette_step(meta, step) for step in combined)
        or any(k == "mouse_path" for k, _ in combined)
        or (
            precision
            and any(k in STROKES for k, _ in steps)
            and (pending or len(steps) > 1)
        )
    ):
        return SEPARATE
    for tool, args in steps:
        if (
            tool in STROKES
            and (precision or tool == "mouse_path" or popover(meta))
            and (error := stroke_error(tool, args, meta, selection))
        ):
            return error
    return None


def stroke_error(tool, args, meta, selection):
    if popover(meta):
        return CLOSE
    x, y = args.points[0] if tool == "mouse_path" else (args.from_x, args.from_y)
    if at_point(meta, x, y):
        return "Stroke starts on a control. Clear the obstruction and verify the canvas start point."
    if meta:
        for e in meta.ax_elements:
            if (e.value or "").casefold() in {"1", "true", "selected", "on", "checked"}:
                if (e.label or "").casefold() in SELECT:
                    selection = True
                elif PEN.fullmatch(e.label or ""):
                    selection = False
    if selection and not re.search(
        r"\b(?:resize|handle|endpoint|reposition|move|rotate|stretch|select)\b",
        args.reason,
        re.IGNORECASE,
    ):
        return "Selection is active. Activate a pen and verify on a fresh frame, or insert a native Line."
    return None
