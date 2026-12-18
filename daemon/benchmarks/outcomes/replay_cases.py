# ABOUTME: Offline forensic replay: synthetic or real daemon traces of known live failures, checked against detectors.
# ABOUTME: Each case also probes the daemon's own progress/outcome/voice logic and the visual graders, fully deterministic.
"""Run ``uv run python -m benchmarks.outcomes.replay_cases`` from ``daemon/``.

A *case* bundles one failure seen in the field (2026-12-15):

* ``clock-thrash``      Freeform clock: colour pickers re-clicked until the 18-action cap
* ``ssl-silent``        an SSL error ended a turn with no message at all
* ``whisper-phantom``   a -47 dBFS clip became a real 18-action turn
* ``off-target``        refused clicks consumed the action budget

For every case the harness asserts three independent things:

1. **Detectors** (this file) flag the failure in a daemon.jsonl-shaped trace, and stay quiet on
   the clean control trace.
2. **Probes** drive the daemon's own logic (``progress.Progress``, ``outcomes.Outcome``,
   ``voice.phantom``, ``state.Session.run``) and report ``caught``, ``missed`` or ``skipped``
   when the symbol does not exist yet. A ``missed`` probe fails the case.
3. **Graders** score the final screen of the failed run and must fail it with a diagnostic.

Real traces load with :func:`load_trace`; the synthetic ones mirror their event shapes.
"""

import inspect
import json
import math
import os
import sys
import uuid
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path
from types import SimpleNamespace

from .graders import clock, geometry

PHANTOM_PEAK_RMS = 0.009  # about -41 dBFS: below this a clip is room noise unless it plainly sounds like a command
OK_REASONS = {
    "task_complete",
    "instant_complete",
    "speed_changed",
    "speech_finished",
    "stop",
}
THRASH_REPEATS = 3
ACTION_CAP = 18


# ---------------------------------------------------------------------------
# Trace construction and loading
# ---------------------------------------------------------------------------


def event(kind, t, turn=None, /, **payload):
    """One recorder line: ``t`` is seconds from the start of the trace."""
    return {
        "ts": 1_800_000_000_000 + int(t * 1000),
        "event": kind,
        "turn_id": turn,
        "payload": payload,
    }


def out(t, kind, /, **payload):
    return event("ipc.out", t, None, type=kind, payload=payload)


def load_trace(path):
    """Read a ``daemon.jsonl`` file (or the folder holding one) into a list of events."""
    path = Path(path)
    path = path / "daemon.jsonl" if path.is_dir() else path
    rows = []
    for line in path.read_text().splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict) and "event" in row:
            rows.append(row)
    return rows


def default_log_root():
    return Path(
        os.environ.get("OPENDIVE_LOG_DIR") or Path.home() / ".local/share/opendive/logs"
    )


def real_clock_session():
    """The 2026-12-15 Freeform clock session if it is still on disk, else ``None``."""
    found = sorted(default_log_root().glob("20261215_171710_*/daemon.jsonl"))
    return found[0] if found else None


class Script:
    """Builds a turn: tool calls, results and the closing events, with a running clock."""

    def __init__(self, text, *, turn="T1", start=0.0):
        self.turn, self.t, self.rows = turn, start, []
        self.dispatched, self.completed = 0, Counter()
        self.rows.append(
            event(
                "turn.start",
                self.t,
                turn,
                text=text,
                mode="act",
                speed="normal",
                budget=ACTION_CAP,
            )
        )

    def act(self, tool, *, error=None, **args):
        self.t += 0.7
        batch = str(uuid.uuid4())
        self.rows.append(
            event(
                "model.tool",
                self.t,
                self.turn,
                id=f"call_{len(self.rows)}",
                name=tool,
                arguments=args,
            )
        )
        self.rows.append(
            event(
                "action.execute",
                self.t,
                self.turn,
                batch_id=batch,
                actions=[{"tool": tool, "args": args}],
            )
        )
        self.dispatched += 1
        self.t += 0.1
        self.rows.append(
            event(
                "action.result",
                self.t,
                self.turn,
                batch_id=batch,
                status="error" if error else "ok",
                completed_count=0 if error else 1,
                error=error,
            )
        )
        if not error:
            self.completed[tool] += 1
        return self

    def end(self, reason, *messages):
        """Close the turn. ``messages`` are ``(ipc type, payload)`` pairs sent around the end."""
        if reason == "action_limit":
            self.rows.append(
                event("action.limit", self.t, self.turn, dispatched=self.dispatched)
            )
        for kind, payload in messages:
            self.rows.append(out(self.t, kind, **payload))
        self.rows.append(
            event(
                "turn.end",
                self.t,
                self.turn,
                reason=reason,
                state="THINKING",
                elapsed_ms=int(self.t * 1000),
                dispatched=self.dispatched,
                completed=dict(self.completed),
            )
        )
        return self.rows


OFF_TARGET = "off_target: click landed outside the active app's window; check 0..1000 normalized coordinates or call focus_app first"
LIMIT_TEXT = "Stopped at the 18-action limit in Freeform. I clicked 16 times but couldn't verify the result."


def clock_thrash_trace():
    """The real 17:18:09 turn: shape inserted, then 15 actions of colour and picker thrash."""
    s = Script("Could you build me a clock on here?", turn="clock")
    s.act("mouse_click", element_id="e22").act("mouse_click", element_id="e32")
    s.act("mouse_click", element_id="e22")  # reopened the shape picker "to inspect"
    s.act(
        "mouse_click", x=745, y=495, error=OFF_TARGET
    )  # raw guess landed on another app
    s.act("mouse_click", element_id="e22").act("mouse_click", x=678, y=375).act(
        "mouse_click", x=550, y=469
    )
    s.act("mouse_click", x=511, y=647).act(
        "mouse_click", x=500, y=848, error=OFF_TARGET
    )
    for element in ("e15", "e35", "e15", "e15", "e34", "e35", "e21", "e13"):
        s.act("mouse_click", element_id=element)
    s.act("mouse_click", element_id="e19")
    return s.end(
        "action_limit", ("transcript.append", {"role": "assistant", "text": LIMIT_TEXT})
    )


def ssl_silent_trace():
    """The real 17:16:33 turn: two key presses, then an SSLError ended the turn with no message."""
    s = Script(
        "Okay, so let's build a map of the United States on here.",
        turn="ssl",
        start=80.9,
    )
    s.act("batch_actions")
    return s.end(
        "unexpected_error",
        (
            "state.changed",
            {
                "state": "LISTENING",
                "previous": "THINKING",
                "reason": "unexpected_error",
            },
        ),
    )


def phantom_trace():
    """The real 17:15:53 clip: -47 dBFS ambient noise, Whisper wrote seven words, 18 actions ran."""
    rows = [
        event(
            "vad.start",
            40.85,
            None,
            ptt=False,
            state="LISTENING",
            rms=0.0025,
            speech_prob=0.329,
        ),
        event(
            "vad.end",
            42.15,
            None,
            path="audio/0002_user.wav",
            kind="user",
            ptt=False,
            duration_ms=2560,
            peak_rms=0.0045,
            rms=0.0021,
        ),
        event(
            "whisper.final",
            43.43,
            None,
            text=PHANTOM_TEXT,
            latency_ms=1270,
            path="audio/0002_user.wav",
            ptt=False,
        ),
    ]
    s = Script(PHANTOM_TEXT, turn="phantom", start=43.43)
    for index in range(ACTION_CAP):
        s.act("mouse_click", element_id=f"e{index + 1}")
    return rows + s.end(
        "action_limit", ("transcript.append", {"role": "assistant", "text": LIMIT_TEXT})
    )


PHANTOM_TEXT = "strengthen the creator of test Defiance Acadworksfaige gereal failed solution .. Charlotte Estevez relaygun Nick Fan eleven professor general registration yahoo"


def off_target_trace():
    """Five refused clicks in a row; each still counted against the 18-action cap."""
    s = Script("Click the blue button.", turn="offtarget")
    for index in range(5):
        s.act("mouse_click", x=700 + index, y=500, error=OFF_TARGET)
    s.act("mouse_click", element_id="e9")
    return s.end(
        "off_target_limit",
        (
            "turn.outcome",
            {
                "status": "blocked",
                "code": "off_target_limit",
                "message": "I couldn't locate the control.",
            },
        ),
    )


def clean_trace():
    """A healthy turn: loud speech, distinct controls, a visible v1.3 outcome."""
    rows = [
        event(
            "vad.end",
            0.5,
            None,
            path="audio/0001_user.wav",
            kind="user",
            ptt=False,
            duration_ms=3400,
            peak_rms=0.15,
            rms=0.04,
        ),
        event(
            "whisper.final",
            0.9,
            None,
            text="Open Calendar and add lunch at noon.",
            latency_ms=60,
            path="audio/0001_user.wav",
            ptt=False,
        ),
    ]
    s = Script("Open Calendar and add lunch at noon.", turn="clean", start=0.9)
    for element in ("e3", "e8", "e12", "e5", "e21"):
        s.act("mouse_click", element_id=element)
    return rows + s.end(
        "task_complete",
        (
            "turn.outcome",
            {"status": "completed", "code": "ok", "message": "Added lunch at noon."},
        ),
    )


# ---------------------------------------------------------------------------
# Detectors
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Finding:
    code: str
    turn: str | None
    detail: str
    evidence: dict = field(default_factory=dict, compare=False, hash=False)


def turns_of(events):
    """Group events by ``turn_id`` (turn-less events such as audio are excluded)."""
    grouped = {}
    for row in events:
        if row.get("turn_id"):
            grouped.setdefault(row["turn_id"], []).append(row)
    return grouped


def _target(call):
    args = call["payload"].get("arguments") or {}
    if args.get("element_id"):
        return f"id:{args['element_id']}"
    if "x" in args and "y" in args:
        return f"xy:{round(args['x'] / 25)}:{round(args['y'] / 25)}"  # clicks within ~25 units are the same spot
    return None


def detect_thrash(events):
    out_rows = []
    for turn, rows in turns_of(events).items():
        clicks = [
            r
            for r in rows
            if r["event"] == "model.tool"
            and r["payload"].get("name") in ("mouse_click", "ax_action")
        ]
        counts = Counter(t for t in map(_target, clicks) if t and t.startswith("id:"))
        hot = {
            k.removeprefix("id:"): n for k, n in counts.items() if n >= THRASH_REPEATS
        }
        if hot:
            top = max(hot, key=hot.get)
            out_rows.append(
                Finding(
                    "control_thrash",
                    turn,
                    f"{top} clicked {hot[top]} times in one turn",
                    {"controls": hot},
                )
            )
    return out_rows


def detect_budget(events):
    return [
        Finding(
            "budget_exhausted",
            turn,
            f"{r['payload'].get('dispatched', ACTION_CAP)} actions used, goal unverified",
            dict(r["payload"]),
        )
        for turn, rows in turns_of(events).items()
        for r in rows
        if r["event"] == "turn.end" and r["payload"].get("reason") == "action_limit"
    ]


def detect_refusals(events):
    found = []
    for turn, rows in turns_of(events).items():
        refused = sum(
            1
            for r in rows
            if r["event"] == "action.result"
            and str(r["payload"].get("error") or "").startswith("off_target")
        )
        if not refused:
            continue
        found.append(
            Finding(
                "off_target_refusal",
                turn,
                f"{refused} click(s) refused as off-target",
                {"refused": refused},
            )
        )
        end = next((r["payload"] for r in rows if r["event"] == "turn.end"), None)
        if (
            end
            and end.get("dispatched", 0) - sum((end.get("completed") or {}).values())
            >= refused
        ):
            found.append(
                Finding(
                    "refusals_charged",
                    turn,
                    f"{refused} refusal(s) counted against the {ACTION_CAP}-action cap",
                    {"refused": refused},
                )
            )
    return found


def detect_silent_ends(events):
    """Failure-ish turn ends with no v1.3 outcome, no ``state.changed.message`` and no assistant text."""
    found = []
    for turn, rows in turns_of(events).items():
        end = next((r for r in rows if r["event"] == "turn.end"), None)
        if end is None:
            continue
        reason = str(end["payload"].get("reason", ""))
        if reason in OK_REASONS or reason.startswith("cancelled"):
            continue
        window = [
            r
            for r in events
            if r["event"] == "ipc.out"
            and end["ts"] - 1500 <= r["ts"] <= end["ts"] + 2000
        ]
        kinds = [
            (r["payload"].get("type"), r["payload"].get("payload") or {})
            for r in window
        ]
        if any(k == "turn.outcome" for k, _ in kinds) or any(
            k == "state.changed" and p.get("message") for k, p in kinds
        ):
            continue
        spoken = any(
            k == "transcript.append"
            and p.get("role") in ("assistant", "safety")
            and p.get("text")
            for k, p in kinds
        )
        if spoken:
            found.append(
                Finding(
                    "transcript_only_end",
                    turn,
                    f"{reason}: explained only in the transcript list",
                    {"reason": reason},
                )
            )
        else:
            found.append(
                Finding(
                    "silent_failure",
                    turn,
                    f"{reason}: the user saw and heard nothing",
                    {"reason": reason},
                )
            )
    return found


def detect_phantoms(events):
    """A ``whisper.final`` whose clip was room noise yet started a turn that acted on the desktop."""
    found, last_clip = [], {}
    starts = [r for r in events if r["event"] == "turn.start"]
    for row in events:
        if row["event"] == "vad.end":
            last_clip[row["payload"].get("path")] = row["payload"]
        if row["event"] != "whisper.final":
            continue
        clip = last_clip.get(row["payload"].get("path"))
        if not clip or clip.get("peak_rms", 1.0) >= PHANTOM_PEAK_RMS:
            continue
        text = row["payload"].get("text", "")
        turn = next(
            (
                s
                for s in starts
                if s["payload"].get("text") == text and s["ts"] >= row["ts"] - 50
            ),
            None,
        )
        acted = turn and any(
            r["event"] == "action.execute"
            for r in events
            if r.get("turn_id") == turn["turn_id"]
        )
        if acted:
            dbfs = 20 * math.log10(max(clip["peak_rms"], 1e-9))
            found.append(
                Finding(
                    "phantom_turn",
                    turn["turn_id"],
                    f"{dbfs:.0f} dBFS clip became an acting turn: {text[:48]!r}",
                    {"peak_rms": clip["peak_rms"], "dbfs": round(dbfs, 1)},
                )
            )
    return found


DETECTORS = (
    detect_thrash,
    detect_budget,
    detect_refusals,
    detect_silent_ends,
    detect_phantoms,
)


def analyze(events):
    return [f for detector in DETECTORS for f in detector(events)]


def codes(findings):
    return {f.code for f in findings}


# ---------------------------------------------------------------------------
# Probes of the daemon's own logic
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Probe:
    name: str
    status: str  # caught | missed | skipped
    detail: str = ""


def _daemon():
    """Import the daemon modules a probe needs, or ``None`` if the package is unavailable."""
    try:
        from opendive_daemon import outcomes, progress, protocol, state, voice
    except ImportError:
        return None
    return SimpleNamespace(
        outcomes=outcomes,
        progress=progress,
        protocol=protocol,
        state=state,
        voice=voice,
    )


def probe_loop_detection():
    daemon = _daemon()
    if not daemon or not hasattr(daemon.progress.Progress, "track"):
        return Probe("loop_detection", "skipped", "Progress.track not available")
    protocol = daemon.protocol

    def frame(popover):
        elements = [
            protocol.Element(
                id="e15", role="AXButton", label="Fill Inspector", bounds=[0, 0, 10, 10]
            )
        ]
        if popover:
            elements.append(
                protocol.Element(
                    id="e35", role="AXButton", label="white", bounds=[20, 20, 30, 30]
                )
            )
        return protocol.FrameMeta(
            frame_id=str(uuid.uuid4()),
            mime_type="image/jpeg",
            display_id=1,
            width=1024,
            height=576,
            trigger="post_action",
            frontmost_app=protocol.App(
                name="Freeform", bundle_id="com.apple.freeform", window_title="Untitled"
            ),
            ax_elements=elements,
            redacted_regions=[],
        )

    closed, opened, progress = frame(False), frame(True), daemon.progress.Progress()
    click = [("mouse_click", SimpleNamespace(element_id="e15"))]
    for index in range(
        12
    ):  # the same control toggling its popover: the shape of the clock loop
        old, new = (closed, opened) if index % 2 == 0 else (opened, closed)
        if progress.track(click, old, new, True):
            return Probe(
                "loop_detection", "caught", f"flagged after {index + 1} transitions"
            )
    return Probe(
        "loop_detection", "missed", "12 toggles of one control raised no loop signal"
    )


def probe_off_target_budget():
    daemon = _daemon()
    if not daemon:
        return Probe("off_target_budget", "skipped", "daemon package unavailable")
    progress = daemon.progress.Progress()
    refused = SimpleNamespace(error=OFF_TARGET, status="error", completed_count=0)
    step = [("mouse_click", SimpleNamespace(x=745, y=495))]
    for _ in range(5):
        progress.dispatch(step)
        progress.acknowledge(step, refused, "Freeform")
    charged = progress.dispatched
    if charged:
        return Probe(
            "off_target_budget",
            "missed",
            f"5 refusals still charged {charged} action(s)",
        )
    if not progress.off_target_limit:
        return Probe(
            "off_target_budget",
            "missed",
            "5 refused clicks never tripped off_target_limit",
        )
    return Probe(
        "off_target_budget", "caught", "refusals are refunded and trip off_target_limit"
    )


def probe_budget_for_creative_task():
    daemon = _daemon()
    if not daemon or not hasattr(daemon.progress, "budget_ceiling"):
        return Probe(
            "budget_ceiling", "skipped", "progress.budget_ceiling not available"
        )
    ceiling = daemon.progress.budget_ceiling("Could you build me a clock on here?")
    simple = daemon.progress.budget_ceiling("open calendar")
    if ceiling > ACTION_CAP >= simple:
        return Probe(
            "budget_ceiling",
            "caught",
            f"clock request may use up to {ceiling} actions, simple ones {simple}",
        )
    return Probe(
        "budget_ceiling",
        "missed",
        f"build-a-clock ceiling is {ceiling}, same as a simple command ({simple})",
    )


FAILURE_CODES = {
    "unexpected_error": "unexpected_error",
    "network_error": "network_error",
    "action_limit": "action_limit",
    "loop_detected": "loop_detected",
    "off_target_limit": "off_target_limit",
}


def probe_outcome_messages():
    daemon = _daemon()
    if not daemon or not hasattr(daemon.outcomes, "Outcome"):
        return Probe("outcome_messages", "skipped", "outcomes.Outcome not available")
    bad = []
    for reason, code in FAILURE_CODES.items():
        outcome = daemon.outcomes.Outcome(str(uuid.uuid4())).finish(reason, 3, ())
        if outcome is None or outcome.code != code or not outcome.message.strip():
            bad.append(reason)
    return Probe(
        "outcome_messages",
        "missed" if bad else "caught",
        f"no visible message for {bad}"
        if bad
        else f"{len(FAILURE_CODES)} failure reasons all produce a message",
    )


def probe_ssl_is_a_network_failure():
    import ssl

    daemon = _daemon()
    if not daemon:
        return Probe("ssl_network_error", "skipped", "daemon package unavailable")
    if not issubclass(ssl.SSLError, OSError):
        return Probe("ssl_network_error", "missed", "ssl.SSLError is not an OSError")
    try:
        source = inspect.getsource(
            daemon.state.Session.run_turn
            if hasattr(daemon.state.Session, "run_turn")
            else daemon.state.Session.run
        )
        caller = inspect.getsource(daemon.state.Session.run)
    except (OSError, TypeError):
        return Probe("ssl_network_error", "skipped", "source unavailable")
    handled = "OSError" in source or "OSError" in caller
    return Probe(
        "ssl_network_error",
        "caught" if handled else "missed",
        "OSError handled around the model call"
        if handled
        else "SSLError (an OSError) escapes Session.run",
    )


def probe_phantom_gate():
    daemon = _daemon()
    if not daemon or not hasattr(daemon.voice, "phantom"):
        return Probe("phantom_gate", "skipped", "voice.phantom not available")
    clip = (
        0.0045,
        2560,
        0.329,
    )  # the real clip: peak rms, duration ms as an upper bound on speech, VAD peak
    gated = daemon.voice.phantom(PHANTOM_TEXT, *clip)
    command = daemon.voice.phantom("Open Calendar", 0.0045, 700, 0.9)
    loud = daemon.voice.phantom(
        "Okay, in the Freeform app, let's build a globe.", 0.13, 5000, 0.99
    )
    if gated and not loud and not command:
        return Probe(
            "phantom_gate",
            "caught",
            "noise rejected; a quiet command and loud speech kept",
        )
    return Probe(
        "phantom_gate",
        "missed",
        f"noise gated={gated}, quiet command gated={command}, loud speech gated={loud}",
    )


# ---------------------------------------------------------------------------
# Final-screen replay through the visual graders
# ---------------------------------------------------------------------------


def failed_clock_image():
    """Synthetic twin of /tmp/opendive-clock-result.png: white disc, one faint line, off-center."""
    canvas = geometry.Canvas(321, 323, (28, 28, 28))
    canvas.dot_grid(31, (70, 70, 74))
    canvas.disc(144.5, 167.0, 93.4, (255, 255, 255))
    canvas.line((168, 127), (168, 197), 1.6, (205, 205, 205))
    return canvas.image()


@dataclass(frozen=True)
class Case:
    id: str
    title: str
    build: callable
    expected: frozenset
    probes: tuple = ()
    image: callable = None
    grade: callable = None
    must_fail_with: tuple = ()  # substrings every grade diagnostic list must contain


CASES = (
    Case(
        "clock-thrash",
        "Freeform clock: colour pickers re-clicked until the cap, only a circle and one line drawn",
        clock_thrash_trace,
        frozenset(
            {
                "control_thrash",
                "budget_exhausted",
                "off_target_refusal",
                "refusals_charged",
                "transcript_only_end",
            }
        ),
        (probe_loop_detection, probe_budget_for_creative_task, probe_outcome_messages),
        failed_clock_image,
        lambda image: clock.grade(image, {"hour": 10, "minute": 10}),
        ("only 1 line", "missing second hand", "off-center"),
    ),
    Case(
        "ssl-silent",
        "An SSLError ended the turn and the user saw nothing",
        ssl_silent_trace,
        frozenset({"silent_failure"}),
        (probe_ssl_is_a_network_failure, probe_outcome_messages),
    ),
    Case(
        "whisper-phantom",
        "A -47 dBFS clip was transcribed as seven nonsense words and ran 18 desktop actions",
        phantom_trace,
        frozenset({"phantom_turn", "budget_exhausted", "transcript_only_end"}),
        (probe_phantom_gate,),
    ),
    Case(
        "off-target",
        "Refused off-target clicks consumed the action budget",
        off_target_trace,
        frozenset({"off_target_refusal", "refusals_charged"}),
        (probe_off_target_budget,),
    ),
    Case("clean-control", "A healthy turn raises no finding", clean_trace, frozenset()),
)


@dataclass
class CaseResult:
    case: Case
    findings: list
    probes: list
    grade: object = None
    problems: list = field(default_factory=list)

    @property
    def ok(self):
        return not self.problems


def run_case(case, events=None):
    events = events if events is not None else case.build()
    findings = analyze(events)
    result = CaseResult(case, findings, [probe() for probe in case.probes])
    found = codes(findings)
    for code in sorted(case.expected - found):
        result.problems.append(f"detector missed {code}")
    for code in sorted(found - case.expected):
        result.problems.append(f"unexpected finding {code}")
    for probe in result.probes:
        if probe.status == "missed":
            result.problems.append(f"daemon probe {probe.name} missed: {probe.detail}")
    if case.grade and case.image:
        result.grade = case.grade(case.image())
        if result.grade.passed:
            result.problems.append(
                f"grader passed a failed run ({result.grade.score:.0f}/100)"
            )
        joined = " | ".join(result.grade.diagnostics)
        for needle in case.must_fail_with:
            if needle not in joined:
                result.problems.append(f"grader diagnostics lack {needle!r}")
    return result


def run_all():
    return [run_case(case) for case in CASES]


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "--real":
        events = load_trace(argv[1])
        for finding in analyze(events):
            print(f"{finding.code:20} {finding.turn}  {finding.detail}")
        return 0
    failures = 0
    print(f"{'case':18} {'result':6} findings / probes / grade")
    for result in run_all():
        grade = (
            f" grade={result.grade.score:.0f}{' HARD FAIL' if result.grade.hard_fail else ''}"
            if result.grade
            else ""
        )
        probes = ", ".join(f"{p.name}:{p.status}" for p in result.probes)
        print(
            f"{result.case.id:18} {'ok' if result.ok else 'FAIL':6} {sorted(codes(result.findings))} [{probes}]{grade}"
        )
        for problem in result.problems:
            print(f"    ! {problem}")
        failures += not result.ok
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
