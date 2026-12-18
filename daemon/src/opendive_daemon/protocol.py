"""Version 1 with negotiated 1.4 extensions. Validate both directions at the socket boundary."""

import struct
import time
from enum import StrEnum
from typing import Annotated, Literal, Self
from uuid import uuid4

from pydantic import UUID4, BaseModel, ConfigDict, Field, create_model, model_validator

CAPABILITIES = [
    "post_action_push",
    "roi_capture",
    "frame_timing",
    "reactive_reflex",
    "turn_outcomes",
    "app_introspection",
    "native_commands",
    "hermes_bridge",
    "mcp_broker",
]
MODEL = "deepseek/deepseek-v4.1-flash-1214"
Mode = Literal["act", "guide"]
Speed = Literal["normal", "fastest"]
Coord = Annotated[int, Field(ge=0, le=1000)]
Bounds = Annotated[list[Coord], Field(min_length=4, max_length=4)]
Point = Annotated[list[Coord], Field(min_length=2, max_length=2)]
Level = Annotated[float, Field(ge=0, le=1)]
UID = Annotated[str, Field(pattern=r"(?i)^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$")]
Name = Annotated[str, Field(min_length=1)]
Desktop = Literal[
    "mouse_click",
    "mouse_move",
    "mouse_drag",
    "menu_select",
    "ax_action",
    "mouse_path",
    "scroll",
    "type_text",
    "key_press",
    "focus_app",
    "wait",
]


class State(StrEnum):
    IDLE = "IDLE"
    LISTENING = "LISTENING"
    THINKING = "THINKING"
    ACTING = "ACTING"
    GUIDING = "GUIDING"
    PAUSED_USER_TAKEOVER = "PAUSED_USER_TAKEOVER"
    COUNTDOWN_BUFFER = "COUNTDOWN_BUFFER"
    AWAITING_CONFIRMATION = "AWAITING_CONFIRMATION"


class Schema(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, allow_inf_nan=False)


class Display(Schema):
    id: int
    name: str
    width: int
    height: int
    scale: float


class Settings(Schema):
    mode: Mode = "act"
    speed: Speed = "normal"
    model: Name = MODEL
    openrouter_api_key: str = Field(default="", repr=False)
    zdr_only: bool = False
    sort_latency: bool = True
    spend_cap_usd: float | None = Field(default=None, ge=0)
    voice: str = Field(default="af_heart", pattern="^[a-z]{2}_[a-z0-9_]+$")
    ptt_enabled: bool = False
    ptt_active: bool = False
    mic_muted: bool = False
    tts_enabled: bool = True
    local_text_log: bool = True
    display: Display | None = None


class Element(Schema):
    id: Name
    role: str
    label: str | None = None
    value: str | None = None
    bounds: Bounds
    secure: bool = False

    @model_validator(mode="after")
    def redact(self) -> Self:
        if self.secure or self.role == "AXSecureTextField":
            self.secure = True
            self.value = "[SECURE_FIELD]"
        return self


def schema(model_name, **fields):
    return create_model(
        model_name,
        __base__=Schema,
        **{k: v if isinstance(v, tuple) else (v, ...) for k, v in fields.items()},
    )


class App(Schema):
    name: str
    bundle_id: str | None = None
    window_title: str | None = None

    @model_validator(mode="after")
    def normalize(self) -> Self:
        self.bundle_id = self.bundle_id or ""
        self.window_title = self.window_title or ""
        return self


Empty = schema("Empty")
Reason = schema("Reason", reason=str)
Region = schema("Region", reason=str, bounds=Bounds)


class Timing(Schema):
    captured_at_ms: float | None = None
    frame_age_ms: float | None = None
    compose_ms: float | None = None
    ax_ms: float | None = None
    bytes: int | None = None


class CaptureAfter(Schema):
    observation_id: UID
    max_edge: int
    quality: int
    include_ax: bool
    settle_ms_max: int


class FrameMeta(Schema):
    frame_id: UID
    mime_type: Literal["image/webp", "image/jpeg"]
    display_id: int
    width: int
    height: int
    trigger: Literal["on_demand", "diff", "post_action", "roi", "reactive_end"]
    batch_id: UID | None = None
    observation_id: UID | None = None
    basis_frame_id: UID | None = None
    roi: Bounds | None = None
    settled: bool | None = None
    settle_ms: float | None = None
    timing: Timing | None = None
    frontmost_app: App | None = None
    ax_elements: list[Element]
    redacted_regions: list[Region]

    @model_validator(mode="after")
    def default_app(self) -> Self:
        if self.frontmost_app is None:
            self.frontmost_app = App(name="Desktop", bundle_id="", window_title="")
        return self


Byte = Annotated[int, Field(ge=0, le=255)]
Count = Annotated[int, Field(ge=1, le=300)]
Milliseconds = Annotated[int, Field(ge=1, le=60000)]


class Signature(Schema):
    rgb: Annotated[list[Byte], Field(min_length=3, max_length=3)] | None = None
    tolerance: Byte | None = None
    min_area_px: int | None = Field(default=None, ge=1)
    max_area_px: int | None = Field(default=None, ge=1)
    template_roi: Bounds | None = None
    text: Name | None = None
    ax_role: Name | None = None
    ax_label: Name | None = None
    diff_threshold: Byte | None = None


class ReflexAction(Schema):
    tool: Literal["mouse_click", "key_press"]
    button: Literal["left", "right", "middle"] | None = "left"
    keys: list[Name] | None = None
    offset_x: int = 0
    offset_y: int = 0


class StopOn(Schema):
    signature_absent_ms: Milliseconds | None = None
    count: Count | None = None


class ReactiveClick(Schema):
    mode: Literal[
        "color_blob", "diff_centroid", "template_match", "text_match", "ax_appear"
    ]
    roi: Bounds
    signature: Signature
    action: ReflexAction
    cooldown_ms: int = Field(default=30, ge=0, le=60000)
    stable_frames: int = Field(default=1, ge=1)
    max_actions: Count
    max_cpm: int = Field(gt=0)
    timeout_ms: Milliseconds
    stop_on: StopOn = Field(default_factory=StopOn)

    @model_validator(mode="after")
    def check_spec(self) -> Self:
        sig = self.signature
        for box in (self.roi, sig.template_roi):
            if box and (box[0] >= box[2] or box[1] >= box[3]):
                raise ValueError("empty ROI")
        if sig.min_area_px and sig.max_area_px and sig.min_area_px > sig.max_area_px:
            raise ValueError("invalid area range")
        if not {
            "color_blob": sig.rgb,
            "diff_centroid": sig.diff_threshold is not None,
            "template_match": sig.template_roi,
            "text_match": (sig.text or "").strip(),
            "ax_appear": (sig.ax_label or "").strip() or (sig.ax_role or "").strip(),
        }[self.mode]:
            raise ValueError("missing signature for mode")
        if (self.action.tool == "key_press") != bool(self.action.keys):
            raise ValueError("keys required only for key_press")
        return self


class ReactiveStart(ReactiveClick):
    reactive_id: UID
    basis_frame_id: UID | None = None
    display_id: int


class ReactiveEvent(Schema):
    reactive_id: UID
    actions: int = Field(ge=0)
    last_reaction_ms: float | None = None
    stale_rejected: int = Field(ge=0)


class ReactiveEnded(Schema):
    reactive_id: UID
    reason: Literal[
        "done",
        "count_reached",
        "absent_timeout",
        "timeout",
        "user_override",
        "esc_esc",
        "session_stop",
        "window_changed",
        "redacted",
        "blocked_guide_mode",
        "cancelled",
        "error",
    ]
    actions: int = Field(ge=0)
    misses: int = Field(ge=0)
    stale_rejected: int = Field(ge=0)
    elapsed_ms: float
    clicks_per_min: float
    reaction_mean_ms: float | None = None
    reaction_p50_ms: float | None = None
    reaction_p95_ms: float | None = None
    error: str | None = None


InspectionKind = Literal["menu_bar", "ax_subtree", "visual_ocr"]


class IntrospectRequest(Schema):
    request_id: UID
    kind: InspectionKind
    query: str | None = None
    path_prefix: list[Name] | None = None
    element_id: Name | None = None
    roi: Bounds | None = None
    depth: int = 5
    all_roles: bool = True
    max_items: int = 40


class IntrospectResult(Schema):
    request_id: UID
    kind: InspectionKind
    status: Literal["ok", "partial", "error"]
    app: App | None = None
    complete: bool
    elapsed_ms: float
    items: list[dict]
    error: str | None = None


TaskSource = Literal["user", "hermes_cli", "hermes_webui", "hermes_cron", "mcp"]
DecisionRoute = Literal[
    "screen_gui",
    "hermes_background",
    "hybrid_screen_to_hermes",
    "steer_active_job",
    "cancel_active_job",
    "quick_answer",
]
TurnRoute = Literal["instant", DecisionRoute, "ambient_rejected", "mcp_goal"]


class JobUpdate(Schema):
    job_id: Name
    status: Literal[
        "queued",
        "running",
        "progress",
        "steering",
        "needs_input",
        "completed",
        "failed",
        "cancelled",
    ]
    title: Name
    origin_turn_id: str | None = None
    detail: str | None = None
    progress_pct: Annotated[float, Field(ge=0, le=100)] | None = None
    summary: str | None = None
    artifact_paths: list[str] = Field(
        default_factory=list, json_schema_extra={"default": []}
    )
    can_steer: bool = True
    can_cancel: bool = True
    source: Literal["opendive", "hermes_cli", "hermes_webui", "hermes_cron"] | None = (
        None
    )
    error: str | None = None
    ts_ms: int | None = None


class JobCancel(Schema):
    job_id: Name
    reason: str | None = None


class JobSteer(Schema):
    job_id: Name
    instruction: Name


class HermesStatus(Schema):
    available: bool
    url: str | None = None
    model: str | None = None
    mcp_active: bool | None = None
    rate_limited: bool | None = None
    detail: str | None = None
    ts_ms: int | None = None


class PresenceUpdate(Schema):
    screen_locked: bool | None = None
    display_asleep: bool | None = None
    other_mic_active: bool | None = None
    hid_idle_s: float | None = Field(None, ge=0)
    listening_window_expired: bool | None = None
    ts_ms: int | None = None


class _V14TurnOutcome(Schema):
    turn_id: UID
    status: Literal[
        "completed",
        "partial",
        "blocked",
        "failed",
        "cancelled",
        "interrupted",
        "needs_input",
    ]
    code: Literal[
        "ok",
        "action_limit",
        "no_progress",
        "loop_detected",
        "off_target_limit",
        "network_error",
        "model_error",
        "unexpected_error",
        "action_timeout",
        "missing_frame",
        "barge_in",
        "user_override",
        "spend_cap",
        "needs_input",
    ]
    message: Name
    completed: list[str]
    remaining: list[str]
    retryable: bool
    actions: int = Field(ge=0)
    elapsed_ms: int = Field(ge=0)
    route: TurnRoute | None = None
    job_id: str | None = None
    source: TaskSource | None = None


# v1.4 locked the definition key separately from its public schema title.
TurnOutcome = _V14TurnOutcome
TurnOutcome.__name__ = "TurnOutcome"

Incoming = {
    "job.cancel": JobCancel,
    "job.steer": JobSteer,
    "presence.update": PresenceUpdate,
    "introspect.result": IntrospectResult,
    "reactive.event": ReactiveEvent,
    "reactive.ended": ReactiveEnded,
    "ping": Empty,
    "session.start": schema(
        "Start",
        mode=Mode,
        speed=Speed,
        display=Display,
        ptt_enabled=bool,
        tts_enabled=(bool, True),
        capabilities=(list[str], []),
        hermes_enabled=(bool, True),
        hermes_url=(str, "http://127.0.0.1:8642"),
        decision_enabled=(bool, True),
        decision_model=(str, "typesafe/jev-1.16"),
        ambient_gate_enabled=(bool, True),
        listening_window_s=(Annotated[int, Field(ge=0)], 45),
    ),
    "session.stop": Reason,
    "session.pause": Reason,
    "session.resume": Reason,
    "session.config_update": Settings,
    "audio.interrupt": schema(
        "Interrupt",
        reason=Literal["user_click", "user_hotkey", "tts_muted", "user_barge_in"],
    ),
    "user.text_input": schema("Text", text=Name),
    "user.override": schema(
        "Override",
        kind=Literal["mouse_move", "mouse_click", "esc_esc", "stop_button"],
        aborted_batch_id=(UID | None, None),
        last_completed_index=(int, -1),
    ),
    "user.confirmation_response": schema(
        "Response",
        request_id=UID,
        decision=Literal["approve", "deny", "cancel_countdown", "execute_now"],
    ),
    "perception.frame_meta": FrameMeta,
    "action.result": schema(
        "Result",
        action_id=UID,
        batch_id=(UID | None, None),
        status=Literal["ok", "aborted", "blocked_guide_mode", "error"],
        completed_count=int,
        elapsed_ms=int,
        error=(str | None, None),
    ),
    "models.status_request": Empty,
    "models.download_request": Empty,
}
Action = schema("Action", action_id=UID, tool=Desktop, args=dict)
Telemetry = schema(
    "Telemetry",
    prompt_tokens=(int, 0),
    completion_tokens=(int, 0),
    cached_tokens=(int, 0),
    session_cost_usd=(float, 0.0),
    ttft_ms=(int, 0),
)
Transcript = schema(
    "Transcript",
    entry_id=UID,
    role=Literal["user", "assistant", "tool", "safety"],
    text=str,
    tool_summary=(str | None, None),
    telemetry=(Telemetry | None, None),
)
Node = schema("Node", id=Name, label=str, highlight=(bool, False))
Edge = schema("Edge", **{"from": Name, "to": Name, "label": (str, "")})
Stroke = schema("Stroke", points=list[Point], color=(str, "amber"), width=(float, 2.5))
Color = Literal["amber", "blue"]
Highlight = schema(
    "Highlight",
    shape=Literal["box", "circle", "spotlight"],
    bounds=Bounds,
    color=Literal["amber", "blue", "danger"],
    label=str,
    pulse=bool,
)
Arrow = schema("Arrow", **{"from": Point, "to": Point, "color": Color, "label": str})
Callout = schema(
    "Callout", pos=Point, text=str, style=Literal["info", "step", "warning"]
)
Diagram = schema("Diagram", pos=Point, title=str, nodes=list[Node], edges=list[Edge])
Annotation = schema(
    "Annotation",
    id=Name,
    kind=Literal["highlight", "arrow", "callout", "diagram", "draw"],
    ttl_ms=int,
    data=Highlight | Arrow | Callout | Diagram | schema("Draw", strokes=list[Stroke]),
)
Outgoing = {
    "turn.outcome": TurnOutcome,
    "job.update": JobUpdate,
    "hermes.status": HermesStatus,
    "introspect.request": IntrospectRequest,
    "reactive.start": ReactiveStart,
    "reactive.cancel": schema(
        "ReactiveCancel",
        reactive_id=UID,
        reason=Literal["barge_in", "user_override", "session_stop", "daemon_cancel"],
    ),
    "pong": Empty,
    "state.changed": schema(
        "Change",
        state=State,
        previous=State,
        reason=str,
        message=(str | None, None),
        needs_input=(bool, False),
        source=(TaskSource | None, None),
        active_job_id=(str | None, None),
        lockout_until_ms=(int | None, None),
    ),
    "perception.request_frame": schema(
        "Capture",
        reason=Literal["turn_start", "observe", "post_action", "roi"],
        request_id=(UID | None, None),
        include_ax=(bool, True),
        roi=(Bounds | None, None),
        basis_frame_id=(UID | None, None),
        max_edge=int,
        quality=int,
    ),
    "audio.level": schema("Level", rms=Level, speech_prob=Level, is_speaking=bool),
    "audio.stop_playback": schema(
        "Stop",
        reason=Literal["barge_in", "session_stop", "tts_muted", "user_interrupt"],
    ),
    "audio.stt_transcript": schema("STT", text=str, final=bool, latency_ms=int),
    "transcript.append": Transcript,
    "transcript.delta": Transcript,
    "action.execute": schema(
        "Execute",
        batch_id=UID,
        speed=Speed,
        stop_on_ui_change=bool,
        capture_after=(CaptureAfter | None, None),
        actions=Annotated[list[Action], Field(min_length=1, max_length=8)],
    ),
    "action.cancel_batch": schema(
        "Cancel",
        batch_id=UID,
        reason=Literal["barge_in", "user_override", "session_stop"],
    ),
    "overlay.command": schema(
        "Overlay",
        op=Literal["add", "clear"],
        ids=list[str],
        annotation=(Annotation | None, None),
    ),
    "safety.prompt": schema(
        "Prompt",
        request_id=UID,
        risk_level=Literal["medium", "high"],
        title=str,
        description=str,
        action_summary=str,
        anchor_bounds=Bounds,
        countdown_ms=Literal[3000] | None,
    ),
    "models.status": schema(
        "Models",
        stt_ready=bool,
        tts_ready=bool,
        vad_ready=bool,
        downloading=bool,
        progress=Level,
        detail=str,
    ),
}


class Envelope(Schema):
    type: str
    id: UUID4 = Field(default_factory=uuid4)
    ts: int = Field(default_factory=lambda: time.time_ns() // 1_000_000)
    payload: dict


def parse(raw):
    e = Envelope.model_validate_json(raw)
    if len(e.model_fields_set) != 4 or e.type not in Incoming:
        raise ValueError("invalid envelope")
    return e.type, Incoming[e.type].model_validate(e.payload)


def encode(event, **payload):
    body = Outgoing[event].model_validate(payload)
    return Envelope(
        type=event, payload=body.model_dump(exclude_unset=True)
    ).model_dump_json()


HEADER = struct.Struct(">BBH")
MIC, TTS, SCREEN = 1, 2, 3


def unpack(raw):
    if len(raw) < 4:
        raise ValueError("short header")
    channel, flags, seq = HEADER.unpack_from(raw)
    body = raw[4:]
    if flags > 1 or channel not in (MIC, TTS, SCREEN):
        raise ValueError("invalid header")
    if channel == MIC and len(body) != 1024:
        raise ValueError("invalid PCM")
    if channel == TTS and (not body or len(body) % 4):
        raise ValueError("invalid float PCM")
    if channel == SCREEN:
        screen_parts(body)
    return channel, flags, seq, body


def pack(channel, flags, seq, body):
    raw = HEADER.pack(channel, flags, seq % 65536) + body
    unpack(raw)
    return raw


def screen_parts(body):
    if not body or not body[0] or len(body) <= body[0] + 1:
        raise ValueError("invalid frame")
    end = body[0] + 1
    return body[1:end].decode(), body[end:]


def screen(seq, frame_id, image):
    key = frame_id.encode()
    return pack(SCREEN, 0, seq, bytes([len(key)]) + key + image)
