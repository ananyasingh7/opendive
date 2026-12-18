"""Correlate task grades with production recorder counters and Six Clocks."""

import re
from dataclasses import dataclass, field
from math import isfinite

from benchmarks import replay

from .graders.application import GradeResult

_NONCLAIM = re.compile(
    r"\b(?:could(?:n't| not)|cannot|can't|unable|failed|incomplete|unfinished|"
    r"partially|only managed|not (?:done|complete|saved|verified)|"
    r"stopped (?:before|after|at)|still needs?)\b",
    re.IGNORECASE,
)
_OUTCOME_STATUSES = {
    "completed",
    "partial",
    "blocked",
    "failed",
    "cancelled",
    "interrupted",
    "needs_input",
}
_REPORTED_STOPS = {"interrupted", "cancelled", "blocked"}


@dataclass
class Telemetry:
    actions: int = 0
    acknowledged: int = 0
    assessed_actions: int = 0
    ineffective_actions: int = 0
    model_calls: int = 0
    usage_samples: int = 0
    cost_samples: int = 0
    prompt_tokens: int = 0
    completion_tokens: int = 0
    request_bytes: int = 0
    frame_bytes: int = 0
    cost_usd: float = 0.0
    elapsed_ms: float | None = None
    terminal: str | None = None
    communication: str = "none"
    outcome_status: str | None = None
    outcome_code: str | None = None
    clocks: dict[str, list[float]] = field(default_factory=dict)


@dataclass
class Outcome:
    case_id: str
    app: str
    tier: str
    grade: GradeResult | None = None
    telemetry: Telemetry = field(default_factory=Telemetry)
    error: str | None = None
    cleanup_error: str | None = None
    artifacts: dict[str, str] = field(default_factory=dict)


def _payload(row):
    payload = row.get("payload")
    return payload if isinstance(payload, dict) else {}


def outbound_outcome(row, turn_id):
    """The wire payload identifies the turn even if the recorder's current turn changed."""
    if row.get("event") != "ipc.out" or not turn_id:
        return None
    envelope = _payload(row)
    if (
        envelope.get("type") == "turn.outcome"
        and _payload(envelope).get("turn_id") == turn_id
    ):
        return envelope
    return None


def envelope_key(envelope):
    kind, identity = envelope.get("type"), envelope.get("id")
    if isinstance(kind, str) and isinstance(identity, str) and identity:
        return kind, identity
    return None


def app_receipts(app_rows):
    receipts = {}
    for row in app_rows or ():
        if row.get("cat") == "ipc" and row.get("event") == "recv":
            data = row.get("data")
            envelope = data.get("envelope") if isinstance(data, dict) else None
            if isinstance(envelope, dict) and (key := envelope_key(envelope)):
                receipts[key] = envelope
    return receipts


def _explanation(text):
    return isinstance(text, str) and bool(text.strip())


def _completion(text):
    return "blocker" if _NONCLAIM.search(text) else "success"


def _state_notice(envelope, app_rows):
    """Read the app's own explanation for an older state message without text."""
    reason, target = _payload(envelope).get("reason"), envelope_key(envelope)
    matched = False
    for row in app_rows:
        data = row.get("data")
        if not isinstance(data, dict):
            continue
        if row.get("cat") == "ipc" and row.get("event") == "recv":
            received = data.get("envelope")
            if isinstance(received, dict) and received.get("type") == "state.changed":
                if matched:
                    break
                matched = envelope_key(received) == target
        elif (
            matched
            and row.get("cat") == "turn"
            and row.get("event") == "end"
            and data.get("shown") is True
            and data.get("reason") == reason
        ):
            return data.get("text")
    return None


def _record_communication(stat, rows, app_rows, public, ending):
    if ending is None:
        return
    turn_id = rows[ending].get("turn_id")
    receipts = app_receipts(app_rows)
    outcomes = [
        envelope for row in rows if (envelope := outbound_outcome(row, turn_id))
    ]
    outcomes += [
        envelope
        for (kind, _), envelope in receipts.items()
        if kind == "turn.outcome"
        and _payload(envelope).get("turn_id") == turn_id
        and turn_id
    ]
    for envelope in outcomes:
        p = _payload(envelope)
        status = p.get("status")
        if not isinstance(status, str) or status not in _OUTCOME_STATUSES:
            continue
        stat.outcome_status = status
        stat.outcome_code = p.get("code")
        if _explanation(message := p.get("message")):
            stat.communication = (
                _completion(message) if status == "completed" else "blocker"
            )
            return

    # Match the daemon's terminal messages to the app's receipts by wire ID.
    # Legacy transcripts can precede turn.end if they reproduce the public terminal reply.
    for index in range(len(rows) - 1, -1, -1):
        row = rows[index]
        if row.get("event") != "ipc.out" or row.get("turn_id") != turn_id:
            continue
        envelope = receipts.get(envelope_key(_payload(row)))
        if not envelope:
            continue
        kind, p = envelope.get("type"), _payload(envelope)
        if kind == "state.changed" and index > ending:
            message = p.get("message")
            if not _explanation(message):
                message = _state_notice(envelope, app_rows)
        elif kind in {"transcript.append", "transcript.delta"} and p.get("role") in {
            "assistant",
            "tool",
        }:
            message = p.get("text") if not p.get("tool_summary") else None
            if index < ending and not (
                stat.terminal in {"task_complete", "speech_finished"}
                and any(message == text for _, text in public)
            ):
                continue
        else:
            continue
        if _explanation(message):
            completed = stat.outcome_status == "completed" or (
                stat.outcome_status is None and stat.terminal == "task_complete"
            )
            stat.communication = _completion(message) if completed else "blocker"
            return

    if app_rows is not None or stat.outcome_status is not None:
        return
    # Old daemon-only recordings expose the public model tool and terminal reason.
    if stat.terminal == "task_complete":
        text = next(
            (t for kind, t in reversed(public) if kind == "task_complete"), None
        )
        if _explanation(text):
            stat.communication = _completion(text)
    elif stat.terminal in {
        "speech_finished",
        "action_limit",
        "off_target_limit",
        "missing_reactive_frame",
    } and any(kind == "speak" and _explanation(text) for kind, text in public):
        stat.communication = "blocker"


def _number(value):
    if (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and isfinite(value)
        and value >= 0
    ):
        return value
    return 0


def _recorded(value):
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and isfinite(value)
        and value >= 0
    )


def telemetry_from_log(
    rows, app_rows=None, *, unchanged_batches=(), changed_batches=()
):
    """Rows belong to a single task turn. Pixel checks can mark single-action batches unchanged."""
    stat = Telemetry()
    actions, results, frames = {}, {}, {}
    unchanged = set(unchanged_batches)
    changed = set(changed_batches)
    public = []
    ending = None
    for index, row in enumerate(rows):
        event, p = row.get("event"), _payload(row)
        if event == "action.execute" and p.get("batch_id"):
            actions[p["batch_id"]] = p
        elif (
            event == "action.result"
            and p.get("batch_id")
            and p.get("matched") is not False
        ):
            results[p["batch_id"]] = p
        elif event == "llm.request":
            stat.model_calls += 1
            stat.request_bytes += _number(p.get("request_bytes"))
        elif event == "llm.response":
            usage = p.get("usage") or {}
            if _recorded(usage.get("prompt_tokens")) and _recorded(
                usage.get("completion_tokens")
            ):
                stat.usage_samples += 1
            stat.prompt_tokens += _number(usage.get("prompt_tokens"))
            stat.completion_tokens += _number(usage.get("completion_tokens"))
            cost = p.get("cost_usd")
            cost = cost if _recorded(cost) else usage.get("cost")
            if _recorded(cost):
                stat.cost_samples += 1
                stat.cost_usd += cost
        elif event in ("frame.received", "frame.saved") and p.get("frame_id"):
            size = _number((p.get("timing") or {}).get("bytes"))
            if size:
                frames[p["frame_id"]] = size
        elif event == "model.tool" and p.get("name") in {"task_complete", "speak"}:
            args = p.get("arguments") or {}
            if isinstance(args, dict):
                public.append((p["name"], args.get("summary", args.get("text", ""))))
        elif event == "turn.end":
            ending = index
            stat.terminal = p.get("reason")
            stat.elapsed_ms = (
                p.get("elapsed_ms") if _recorded(p.get("elapsed_ms")) else None
            )
            stat.actions = int(_number(p.get("dispatched")))

    stat.frame_bytes = sum(frames.values())
    stat.actions = max(
        stat.actions, sum(len(a.get("actions", ())) for a in actions.values())
    )
    for batch, action in actions.items():
        steps = action.get("actions", ())
        if batch not in results:
            continue
        result = results[batch]
        count = min(len(steps), int(_number(result.get("completed_count"))))
        stat.acknowledged += count
        # Use posted input, failed attempt, or evidence-backed effect; exclude unattempted suffixes.
        for index, step in enumerate(steps):
            if step.get("tool") in {"wait", "mouse_move", "focus_app"}:
                continue
            failed = index == count and result.get("status") == "error"
            captured = index < count and len(steps) == 1
            if failed or captured and batch in unchanged:
                stat.assessed_actions += 1
                stat.ineffective_actions += 1
            elif captured and (
                batch in changed or action.get("effect_verified") is True
            ):
                stat.assessed_actions += 1
    _record_communication(stat, rows, app_rows, public, ending)

    clock_rows = replay.analyze(rows, app_rows)["actions"]
    stat.clocks = {
        clock: [float(r[clock]) for r in clock_rows if _recorded(r.get(clock))]
        for clock in replay.CLOCKS
    }
    return stat


def outcome_label(outcome):
    if outcome.grade is None:
        return "unscored"
    if outcome.grade.complete:
        return "complete"
    if outcome.telemetry.communication == "success":
        return "false success"
    if outcome.telemetry.communication == "none":
        return "silent failure"
    if outcome.telemetry.outcome_status in _REPORTED_STOPS:
        return outcome.telemetry.outcome_status
    return "reported incomplete"


def _rate(count, total):
    return count / total if total else None


def aggregate(outcomes):
    outcomes = list(outcomes)
    labels = [outcome_label(outcome) for outcome in outcomes]
    grades = [o.grade for o in outcomes if o.grade is not None]
    n = len(grades)
    totals = {
        name: sum(getattr(o.telemetry, name) for o in outcomes)
        for name in (
            "actions",
            "acknowledged",
            "assessed_actions",
            "ineffective_actions",
            "model_calls",
            "usage_samples",
            "cost_samples",
            "prompt_tokens",
            "completion_tokens",
            "request_bytes",
            "frame_bytes",
            "cost_usd",
        )
    }
    return {
        "cases": len(outcomes),
        "scored": n,
        "unscored": len(outcomes) - n,
        "cleanup_errors": sum(o.cleanup_error is not None for o in outcomes),
        "complete": labels.count("complete"),
        "completion_rate": _rate(labels.count("complete"), n),
        "partial_score": _rate(sum(grade.score for grade in grades), n),
        "false_success": labels.count("false success"),
        "false_success_rate": _rate(labels.count("false success"), n),
        "silent_failure": labels.count("silent failure"),
        "silent_failure_rate": _rate(labels.count("silent failure"), n),
        **{status: labels.count(status) for status in sorted(_REPORTED_STOPS)},
        **totals,
        "ineffective_action_ratio": _rate(
            totals["ineffective_actions"], totals["assessed_actions"]
        ),
        "coverage_completion_rate": _rate(labels.count("complete"), len(outcomes)),
        "six_clocks_ms": {
            clock: replay.stats(
                [value for o in outcomes for value in o.telemetry.clocks.get(clock, ())]
            )
            for clock in replay.CLOCKS
        },
    }
