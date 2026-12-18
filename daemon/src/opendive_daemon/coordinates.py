"""Planner-only pixel fields for precise pointer work. IPC stays normalized."""

import re

POINTER = {
    "mouse_click": ("x", "y"),
    "mouse_move": ("x", "y"),
    "mouse_drag": ("from_x", "from_y", "to_x", "to_y"),
    "mouse_path": ("points",),
}
PRECISION = re.compile(
    r"\b(?:drag|resize|stretch|rotate|widen|endpoint|handle|draw|sketch|diagram|flowchart|paint|illustrate)\b"
    r"|\b(?:make|create|build|design|insert|add|place)\b.*\b(?:shapes?|rectangles?|circles?|clock|lines?|triangles?|arrows?|polygons?|drawing|canvas|chart|house|globe)\b",
    re.IGNORECASE | re.DOTALL,
)
PIXEL_RULE = (
    "Use screenshot pixels from top left for mouse fields ending _px. Never normalize these. "
    "Use element_id alone for matching AX controls. AX, ROI and all other coordinates stay normalized 0..1000."
)


class PixelError(ValueError):
    """A planner coordinate cannot be mapped to the observed frame."""


def pixel_fields(schema, name):
    """Project only the named mouse tools. The shared normal catalog stays immutable."""
    fields = POINTER[name]

    def rename(k):
        return k + "_px" if k in fields else k

    schema["properties"] = {rename(k): v for k, v in schema["properties"].items()}
    schema["required"] = [rename(k) for k in schema.get("required", [])]
    return schema


def normalized(name, args, size):
    """Convert explicitly tagged pixel fields once, before validation and ROI projection."""
    if not isinstance(args, dict) or not isinstance(name, str):
        return args
    if name == "batch_actions" and isinstance(args.get("actions"), list):
        return args | {
            "actions": [
                step | {"args": normalized(step.get("tool"), step["args"], size)}
                if isinstance(step, dict)
                and "args" in step
                and step.get("tool") != "batch_actions"
                else step
                for step in args["actions"]
            ]
        }
    if name not in POINTER or not any(k.endswith("_px") for k in args):
        return args
    fields = POINTER[name]
    if not size or min(size) <= 0:
        raise PixelError("No current image for pixel input. Observe again.")
    if any(k in args or k + "_px" not in args for k in fields) or "element_id" in args:
        raise PixelError(
            "Use only element_id or one complete set of _px fields. Never mix units."
        )

    def axis(value, i):
        edge = size[i]
        if type(value) is not int or not 0 <= value < edge:
            raise PixelError(
                f"Invalid {'xy'[i]} pixel. Use an integer from 0 to {edge - 1}."
            )
        return round(value * 1000 / edge)

    out = args.copy()
    if name == "mouse_path":
        points = out.pop("points_px")
        if (
            not isinstance(points, list)
            or not 2 <= len(points) <= 512
            or not all(isinstance(p, list) and len(p) == 2 for p in points)
        ):
            raise PixelError("Use points_px with 2–512 [x,y] pixel pairs.")
        out["points"] = [[axis(x, 0), axis(y, 1)] for x, y in points]
    else:
        for k in fields:
            out[k] = axis(out.pop(k + "_px"), int(k.endswith("y")))
    return out
