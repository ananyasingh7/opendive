"""One source of truth for model-visible parameters and dispatch validation."""

import re
from functools import cache, reduce
from operator import or_
from typing import Literal, Self

from pydantic import Field, model_validator
from pydantic.json_schema import SkipJsonSchema

from .coordinates import POINTER, pixel_fields
from .protocol import (
    Bounds,
    Color,
    Coord,
    Edge,
    Name,
    Point,
    ReactiveClick,
    Schema,
    Stroke,
    schema,
)

# Accept old tool arguments without advertising risk tags to the model.
Risk = SkipJsonSchema[Literal["low", "medium", "high"]]


class Delegate(Schema):
    task: Name
    include_screen_text: bool = False
    wait_for_result: bool = True


class Inspect(Schema):
    x1: Coord
    y1: Coord
    x2: Coord
    y2: Coord
    reason: str = ""

    @model_validator(mode="after")
    def rectangle(self):
        if self.x1 >= self.x2 or self.y1 >= self.y2:
            raise ValueError("empty region")
        return self


def viewport(args, roi):
    """Transform validated crop coordinates once, before local dispatch."""

    def scale(x, i):
        return round(roi[i] + x * (roi[i + 2] - roi[i]) / 1000)

    def convert(obj):
        if isinstance(obj, list):
            return [convert(item) for item in obj]
        if not isinstance(obj, dict):
            return obj
        out = {}
        for k, v in obj.items():
            if v is not None and k in (
                "x",
                "x1",
                "x2",
                "from_x",
                "to_x",
                "y",
                "y1",
                "y2",
                "from_y",
                "to_y",
            ):
                out[k] = scale(v, int("y" in k))
            elif k == "pos" and v:
                out[k] = [scale(v[0], 0), scale(v[1], 1)]
            elif k == "roi" and v:
                out[k] = [scale(x, i % 2) for i, x in enumerate(v)]
            elif k == "points":
                out[k] = [[scale(x, 0), scale(y, 1)] for x, y in v]
            else:
                out[k] = convert(v)
        return out

    return type(args).model_validate(convert(args.model_dump()))


class Intent(Schema):
    reason: Name
    risk_level: Risk = "low"

    def wire_args(self):
        """Swift ActionArgs uses the same snake_case names. Omit planner-only fields."""
        return self.model_dump(exclude_none=True, exclude={"reason", "risk_level"})


class Pointer(Intent):
    x: Coord | None = None
    y: Coord | None = None
    element_id: Name | None = None

    @model_validator(mode="after")
    def target(self) -> Self:
        if (self.x is None) != (self.y is None) or (
            self.x is None and not self.element_id and not isinstance(self, Scroll)
        ):
            raise ValueError("provide element_id or x and y")
        return self


class Click(Pointer):
    button: Literal["left", "middle", "right"] = "left"
    clicks: int = Field(default=1, ge=1, le=3)
    modifiers: list[Literal["cmd", "shift", "opt", "ctrl"]] = Field(
        default_factory=list
    )


class Scroll(Pointer):
    dx: int
    dy: int


class Drag(Intent):
    from_x: Coord
    from_y: Coord
    to_x: Coord
    to_y: Coord
    duration_ms: int | None = Field(default=None, ge=0)


class PrecisionDrag(Drag):
    modifiers: list[Literal["cmd", "shift", "opt", "ctrl"]] | None = None


class Discover(Schema):
    query: str | None = None
    path_prefix: list[Name] | None = None


class ReadText(Schema):
    roi: Bounds | None = None

    @model_validator(mode="after")
    def rectangle(self):
        if self.roi and any(self.roi[i] >= self.roi[i + 2] for i in (0, 1)):
            raise ValueError("empty ROI")
        return self


class InspectUI(ReadText):
    element_id: Name | None = None
    all_roles: bool = True


class Native(Intent):
    reason: str = ""


class MenuSelect(Native):
    path: list[Name] | None = Field(None, min_length=1)
    menu_id: Name | None = None

    @model_validator(mode="after")
    def target(self):
        if bool(self.path) == bool(self.menu_id):
            raise ValueError("provide exactly one of path or menu_id")
        return self


class AXAction(Native):
    element_id: Name
    action: Literal[
        "press", "show_menu", "confirm", "increment", "decrement", "set_value"
    ]
    value: str | None = None

    @model_validator(mode="after")
    def check_value(self):
        if (self.action == "set_value") != (self.value is not None):
            raise ValueError("value required only for set_value")
        return self


class MousePath(Native):
    points: list[Point] = Field(min_length=2, max_length=512)
    duration_ms: int = Field(default=320, ge=0, le=10000)
    modifiers: list[Literal["cmd", "shift", "opt", "ctrl"]] = Field(
        default_factory=list
    )


DISCOVERY = {
    "discover_commands": (Discover, "menu_bar"),
    "inspect_ui": (InspectUI, "ax_subtree"),
    "read_screen_text": (ReadText, "visual_ocr"),
}
NATIVE = {"menu_select": MenuSelect, "ax_action": AXAction, "mouse_path": MousePath}


class TypeText(Intent):
    text: Name
    submit: bool = False
    clear_first: bool = False


KEY_ERROR = (
    'Invalid key_press. Use modifiers and ONE key, e.g. ["cmd","n"]. '
    "Use repeat for identical keys or separate key_press actions for a sequence."
)
MODIFIERS = {
    "cmd": "cmd",
    "command": "cmd",
    "⌘": "cmd",
    "meta": "cmd",
    "opt": "opt",
    "option": "opt",
    "alt": "opt",
    "⌥": "opt",
    "ctrl": "ctrl",
    "control": "ctrl",
    "⌃": "ctrl",
    "shift": "shift",
    "⇧": "shift",
}


class Keys(Intent):
    keys: list[Name] = Field(min_length=1)
    repeat: int = Field(default=1, ge=1)

    @model_validator(mode="after")
    def chord(self) -> Self:
        parts = [k.strip().casefold() for k in self.keys]
        modifiers = [MODIFIERS[k] for k in parts if k in MODIFIERS]
        keys = [k for k in parts if k not in MODIFIERS]
        if (
            len(keys) != 1
            or not keys[0]
            or ("+" in keys[0] and keys[0] != "+")
            or len(set(modifiers)) != len(modifiers)
        ):
            raise ValueError(KEY_ERROR)
        self.keys = modifiers + keys
        return self

    def window_error(self, utterance):
        mods = set(self.keys[:-1])
        if mods not in ({"cmd"}, {"cmd", "opt"}):
            return None
        key = self.keys[-1]
        operation = {"m": "minimize", "h": "hide", "q": "quit"}.get(key)
        if key == "w" and "opt" in mods:
            operation = "close"
        if not operation:
            return None
        # Only the current user instruction can authorize a window shortcut.
        command = re.split(
            r"\b(?:saying|that says|with the text)\b", utterance.casefold()
        )[0]
        verb = "minimi[sz]e" if operation == "minimize" else operation
        if re.search(rf"\b{verb}\b", command) and not re.search(
            rf"\b(?:not|never|don['’]t|avoid|without)\b[^.!?]*\b{verb}\b", command
        ):
            return None
        return (
            f"Blocked {'+'.join(self.keys)}. The user did not ask to {operation}. "
            "Leave windows visible and use a different control."
        )


class Focus(Intent):
    app_name: Name


class Wait(Intent):
    ms: int = Field(ge=100, le=5000)


ACTIONS = {
    "mouse_click": Click,
    "mouse_move": Pointer,
    "mouse_drag": Drag,
    "scroll": Scroll,
    "type_text": TypeText,
    "key_press": Keys,
    "focus_app": Focus,
    "wait": Wait,
}
Step = reduce(
    or_,
    [
        schema(tool, tool=Literal[tool], args=args)
        for tool, args in (ACTIONS | NATIVE | {"mouse_drag": PrecisionDrag}).items()
    ],
)


class Batch(Schema):
    actions: list[Step] = Field(min_length=1, max_length=8)
    stop_on_ui_change: bool = True
    risk_level: Risk = "low"


class Overlay(Schema):
    id: Name | None = None
    ttl_ms: int = Field(default=8000, ge=0)


class Highlight(Overlay):
    shape: Literal["box", "circle", "spotlight"]
    element_id: Name | None = None
    x1: Coord | None = None
    y1: Coord | None = None
    x2: Coord | None = None
    y2: Coord | None = None
    color: Literal["amber", "blue", "danger"] = "amber"
    label: str = ""
    pulse: bool = True

    @model_validator(mode="after")
    def target(self) -> Self:
        if not self.element_id and None in (self.x1, self.y1, self.x2, self.y2):
            raise ValueError("missing bounds")
        return self


class Arrow(Overlay):
    from_x: Coord
    from_y: Coord
    to_x: Coord
    to_y: Coord
    label: str = ""
    color: Color = "amber"


class Callout(Overlay):
    x: Coord
    y: Coord
    text: Name
    style: Literal["info", "step", "warning"] = "info"


class DiagramNode(Schema):
    id: Name
    label: Name
    x: Coord | None = None
    y: Coord | None = None
    style: str = ""
    highlight: bool = False


class Diagram(Overlay):
    title: str = ""
    pos: Point | None = None
    nodes: list[DiagramNode] = Field(min_length=1)
    edges: list[Edge]

    @model_validator(mode="after")
    def graph(self) -> Self:
        ids = {n.id for n in self.nodes}
        if len(ids) != len(self.nodes) or any(
            v not in ids for e in self.edges for v in (getattr(e, "from"), e.to)
        ):
            raise ValueError("invalid edges")
        return self


class Draw(Overlay):
    strokes: list[Stroke] = Field(min_length=1)


TOOLS = {
    **ACTIONS,
    "batch_actions": Batch,
    "annotate_highlight": Highlight,
    "annotate_arrow": Arrow,
    "annotate_diagram": Diagram,
    "annotate_callout": Callout,
    "annotate_draw": Draw,
    "clear_annotations": schema("Clear", ids=(list[Name], [])),
    "speak": schema(
        "Speak", text=Name, priority=(Literal["normal", "urgent"], "normal")
    ),
    "task_complete": schema("Complete", summary=Name, keep_annotations=(bool, False)),
}


# The model must explicitly select a public speech tool. Reject even
# tool arguments that look like scratch work or a pasted reasoning trace.
PRIVATE_SPEECH = re.compile(
    r"<[^>]*(?:think|reason|analysis|reflection)|\b(?:analysis|thoughts?|reasoning|plan)\s*:"
    r"|\b(?:the )?user(?:['’]s| is| said| says| wants| asked| asks| requested| needs| has| would| instructed| wrote| told| meant| likely| may| intends)\b"
    r"|\b(?:i (?:need to|should|must|will now|can see|think|have to|could|am going to)|let me|let['’]s think|we (?:should|need to)|chain of thought|tool[_ ]call|task_complete|system prompt)\b"
    r"|(?:^|\n)\s*(?:i['’]ll (?:now |first )?|you (?:asked|want|said)\b|i am now\b)"
    r"|(?:^|\n)\s*(?:step \d+|first,|next,|now,|okay,|ok,)|```",
    re.IGNORECASE,
)


def spoken_reply(text, goal):
    """Keep full public text in the drawer. Don't speak a cut-off sentence."""
    if re.search(
        r"^(?:please\s+)?(?:(?:can|could|would) you\s+)?(?:explain\b|why\b|walk me through\b|read (?:it |this |that )?aloud\b)"
        r"|\b(?:in detail|more details|an explanation|in depth)\b",
        goal.strip(),
        re.IGNORECASE,
    ):
        return text
    first = re.split(r"(?<=[.!?。！？])\s+|(?<=[。！？])", text, maxsplit=1)[0]
    # Long parenthetical expansions (company, exchange and ticker, for example)
    # are useful on screen but very expensive to spell out in speech.
    brief = re.sub(r"^([A-Z]{1,6}) \([^()]+: \1\)", r"\1", first)
    # Prices and percentages expand into many spoken words. Prefer just the
    # first complete clause for numeric lists and explanatory asides.
    if (
        len(brief.split()) <= 15
        and len(brief) <= 110
        and len(re.findall(r"\d", brief)) < 10
        and " — " not in brief
    ):
        return brief
    clause = re.split(r"[,;:]\s+|\s+[—–]\s+", brief, maxsplit=1)[0]
    if (
        3 <= len(clause.split()) <= 15
        and len(clause) <= 110
        and clause.count("(") == clause.count(")")
    ):
        return clause.rstrip(".") + "."
    return "The full response is in the transcript."


def review_text(value, limit):
    """Bound checkpoint data without relaxing the public speech filter."""
    if not isinstance(value, str) or PRIVATE_SPEECH.search(value):
        return None
    value = " ".join(value.split())
    if len(value) > limit:
        value = value[: limit - 1].rstrip() + "…"
    return value or None


def self_focus(name):
    target = "".join(name.casefold().strip().rstrip("/").rsplit("/", 1)[-1].split())
    return target in {"opendive", "opendive.app", "com.opendive.app"}


def public_speech(text):
    if PRIVATE_SPEECH.search(text) or len(text) > 320:
        return None
    text = " ".join(text.split())
    if not text:
        return None
    sentences = re.split(r"(?<=[.!?])\s+", text)
    return " ".join(dict.fromkeys(sentences[:2]))


def validation_hint(exc):
    errors = exc.errors(include_url=False)
    # Batch Step is a union. Ignore errors from mismatched tool variants.
    mismatched = {
        e["loc"][:-1]
        for e in errors
        if e["loc"][-1:] == ("tool",) and e["type"] == "literal_error"
    }
    for e in errors:
        loc = e["loc"]
        if loc[:3] in mismatched:
            continue
        field = ".".join(map(str, loc)) or "arguments"
        value = e["input"]
        if e["type"] == "missing":
            return f"Invalid arguments: supply required field {field}."
        if isinstance(value, (int, float, bool)) or value is None:
            field += f"={value}"
        elif loc and isinstance(value, str) and len(value) <= 64:
            field += f"={value!r}"
        if loc and (
            loc[-1]
            in {"x", "y", "x1", "y1", "x2", "y2", "from_x", "from_y", "to_x", "to_y"}
            or ("roi" in loc and isinstance(loc[-1], int))
        ):
            return f"Invalid arguments: {field} must be an integer (use normalized 0..1000 coordinates, never pixels)."
        return f"Invalid arguments: {field}: {e['msg']}."
    return "Invalid arguments: specify a supported desktop tool and its args."


DESCRIPTIONS = {
    "delegate_to_hermes": "Delegate background research or file work. Never desktop control.",
    "discover_commands": "Find menus and shortcuts",
    "inspect_ui": "Inspect controls and actions",
    "read_screen_text": "Read visible text locally",
    "menu_select": "Run menu command from discover_commands",
    "ax_action": "Observed AX action; set_value edits fields",
    "mouse_path": "Slow drag path: strokes, handles",
    "mouse_click": "Click element_id or x,y 0..1000 normalized",
    "mouse_move": "Hover at x,y 0..1000 normalized",
    "mouse_drag": "Drag between x,y pairs 0..1000 normalized",
    "scroll": "Scroll by signed deltas",
    "type_text": "Type into focused field",
    "key_press": "Press one key chord",
    "focus_app": "Launch or focus app",
    "wait": "Wait for UI change",
    "batch_actions": "Required for predictable multi-step edits",
    "annotate_highlight": "Highlight element_id or rectangle",
    "annotate_arrow": "Draw directional arrow",
    "annotate_diagram": "Draw labeled node graph",
    "annotate_callout": "Show text at point",
    "annotate_draw": "Draw freehand strokes",
    "clear_annotations": "Clear selected or all annotations",
    "speak": "Ask question or explain blocker",
    "task_complete": "Report verified outcome or answer",
    "reactive_click": "Watch and react locally",
    "inspect_region": "Zoom into x,y rectangle 0..1000 normalized",
}


def compact_schema(cls, native=False):
    """Project strict validators to a concise planner schema. Never mutate validators."""
    schema = cls.model_json_schema()

    def project(node):
        if "$ref" in node:
            return project(schema["$defs"][node["$ref"].split("/")[-1]])
        if "anyOf" in node:
            return project(next(x for x in node["anyOf"] if x.get("type") != "null"))
        out = {k: node[k] for k in ("type", "enum", "required") if k in node}
        if "items" in node:
            out["items"] = project(node["items"])
        if "properties" in node:
            out["properties"] = {
                k: project(v)
                for k, v in node["properties"].items()
                if k != "risk_level"
            }
        return out

    if cls is Batch:
        # Step is a union of the eight desktop schemas already in this catalog.
        schema["properties"]["actions"]["items"] = {
            "type": "object",
            "required": ["tool", "args"],
            "properties": {
                "tool": {
                    "type": "string",
                    "enum": list(ACTIONS | NATIVE if native else ACTIONS),
                },
                "args": {"type": "object"},
            },
        }
    if cls is ReactiveClick:
        schema["required"].append("stop_on")
    return project(schema)


class ToolCatalog(list):
    """Static catalog shared by request builders. Treat entries as immutable."""

    fragment = None


@cache
def catalog(guide, capabilities=frozenset(), *, pixels=False):
    available = {
        name: cls
        for name, cls in TOOLS.items()
        if name in {"speak", "task_complete"}
        or guide == (name.startswith("annotate_") or name == "clear_annotations")
    }
    if "delegate_to_hermes" in capabilities and not guide:
        available["delegate_to_hermes"] = Delegate
    if "app_introspection" in capabilities:
        available.update({k: v[0] for k, v in DISCOVERY.items()})
    if not guide and "native_commands" in capabilities:
        available.update(NATIVE)
    if not guide and "reactive_reflex" in capabilities:
        available["reactive_click"] = ReactiveClick
    if "roi_capture" in capabilities:
        available["inspect_region"] = Inspect

    def definition(name, cls):
        if name == "mouse_drag" and pixels:
            cls = PrecisionDrag
        params = compact_schema(cls, "native_commands" in capabilities)
        description = DESCRIPTIONS[name]
        if pixels and name in POINTER:
            params = pixel_fields(params, name)
            description = {
                "mouse_click": "Click element_id or image pixels",
                "mouse_move": "Hover at image pixels",
                "mouse_drag": "Drag in image pixels",
                "mouse_path": "Drag through image pixel pairs",
            }[name]
        return {"name": name, "description": description, "parameters": params}

    return ToolCatalog(
        {
            "type": "function",
            "function": definition(name, cls),
        }
        for name, cls in available.items()
    )


def annotation(args, meta):
    data = args.model_dump(exclude={"id", "ttl_ms"}, exclude_none=True)
    if isinstance(args, Highlight):
        bounds = [data.pop(k, None) for k in ("x1", "y1", "x2", "y2")]
        if key := data.pop("element_id", None):
            bounds = (
                next((e.bounds for e in meta.ax_elements if e.id == key), None)
                if meta
                else None
            )
            if not bounds:
                raise ValueError("unknown element")
        data["bounds"] = bounds
    elif isinstance(args, Arrow):
        for end in ("from", "to"):
            data[end] = [data.pop(end + "_x"), data.pop(end + "_y")]
    elif isinstance(args, Callout):
        data["pos"] = [data.pop("x"), data.pop("y")]
    elif isinstance(args, Diagram):
        first = args.nodes[0]
        data["pos"] = args.pos or [first.x or 0, first.y or 0]
        data["nodes"] = [
            {
                "id": n.id,
                "label": n.label,
                "highlight": n.highlight or n.style == "highlight",
            }
            for n in args.nodes
        ]
    return data
