# ABOUTME: Per-action "six clocks" latency replay over OpenDive flight-recorder logs.
# ABOUTME: Joins daemon.jsonl (and optionally the app log) by batch, turn and call ids.
"""Print where the time went for every desktop action in a recorded session.

Usage (read-only; never writes or modifies a log)::

    cd daemon && uv run python -m benchmarks.replay <daemon.jsonl> \
        [--app-log <app.jsonl>] [--json]
    uv run --directory daemon python -m benchmarks.replay <log>  # from the repo root

``<daemon.jsonl>`` may also be a session directory. With no argument the newest
``latest-daemon/daemon.jsonl`` under ``$OPENDIVE_LOG_DIR`` (default
``~/.local/share/opendive/logs``) is used.

One row per ``action.execute``. All values are milliseconds on the daemon's
monotonic clock (``mono_ms``). The app stamps ``timing.captured_at_ms`` on the same
clock, so frame ages can be computed across both processes. The six clocks follow
one decision cycle. They are adjacent intervals but not a strict partition, so
``cycle_ms`` (request to next request) is reported for comparison.

obs_age_ms
    Age of the evidence the model saw: ``llm.request`` minus the observation
    frame's ``captured_at_ms``. The observation is the newest ``frame.received``
    in that turn before the request. Falls back to ``frame_age_ms`` plus arrival
    delay, then to arrival delay alone (``obs_basis`` says which).
transport_ms
    App to daemon wire time for that frame: ``frame.received`` minus
    (``captured_at_ms`` + ``frame_age_ms``). Loopback IPC only. LLM network time
    is inside ``infer_ms``.
infer_ms
    ``llm.request`` to this action's ``model.tool`` (the tool call is complete).
    ``ttft_ms`` (first token) and ``llm_elapsed_ms`` come from ``llm.response``.
dispatch_ms
    ``model.tool`` to ``action.result``: validation and queueing (``queue_ms``,
    until ``action.execute`` is sent), the app's execution (``exec_ms``, the
    result's ``elapsed_ms``) and the IPC round trip.
app_resp_ms
    How long the screen took to react: the pushed ``post_action`` frame's
    ``settle_ms`` (evidence-based settle measured by the app from the last
    input). If the frame has no ``settle_ms`` it is ``action.result`` to frame
    arrival (``app_resp_basis`` says which).
feedback_ms
    ``post_action`` frame received to the next ``llm.request`` in the turn
    (prompt build, safety and bookkeeping). Empty for the last action of a turn.

``path`` is ``push`` (frame pushed by the app, no fallback), ``fallback`` (the
daemon re-requested the frame after a ``post_action_push`` timeout or on a v1
app) or ``none`` (no post-action frame was recorded).

With ``--app-log`` rows gain ``ipc_ms`` (daemon send to app receive, wall clock,
about +/-1 ms), ``app_compose_ms`` / ``app_ax_ms`` / ``app_wait_ms`` for the pushed
frame, and ``wire_ms`` (app frame sent to daemon received, wall clock).
"""

import argparse
import json
import math
import os
import sys
from datetime import datetime
from pathlib import Path

CLOCKS = (
    "obs_age_ms",
    "transport_ms",
    "infer_ms",
    "dispatch_ms",
    "app_resp_ms",
    "feedback_ms",
)
EXTRAS = ("ttft_ms", "cycle_ms")
APP_EXTRAS = ("ipc_ms", "wire_ms", "app_compose_ms", "app_ax_ms", "app_wait_ms")
PERCENTILES = (50, 95)


def default_log():
    root = os.environ.get("OPENDIVE_LOG_DIR") or "~/.local/share/opendive/logs"
    return Path(root).expanduser() / "latest-daemon" / "daemon.jsonl"


def num(value):
    """A finite number or None. Booleans are not numbers here."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return float(value) if math.isfinite(value) else None


def diff(later, earlier):
    a, b = num(later), num(earlier)
    return None if a is None or b is None else round(a - b, 1)


def percentile(values, q):
    """Linear-interpolated percentile (numpy's default) without a numpy import."""
    ordered = sorted(values)
    if not ordered:
        return None
    if len(ordered) == 1:
        return ordered[0]
    position = (len(ordered) - 1) * q / 100
    low = int(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def load_jsonl(path):
    """Parse JSONL leniently: a truncated or corrupt line is counted, not fatal."""
    path = Path(path)
    if path.is_dir():
        path = path / "daemon.jsonl"
    rows, skipped = [], 0
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except ValueError:
                skipped += 1
                continue
            if isinstance(row, dict):
                rows.append(row)
            else:
                skipped += 1
    return rows, skipped


class Ev:
    """One daemon flight-recorder event, normalised."""

    __slots__ = ("i", "mono", "name", "p", "ts", "turn")

    def __init__(self, i, name, mono, ts, turn, payload):
        self.i, self.name, self.mono, self.ts = i, name, mono, ts
        self.turn, self.p = turn, payload


def daemon_events(rows):
    events = []
    for i, row in enumerate(rows):
        name = row.get("event")
        if not isinstance(name, str):
            continue
        payload = row.get("payload")
        events.append(
            Ev(
                i,
                name,
                num(row.get("mono_ms")),
                num(row.get("ts")),
                row.get("turn_id"),
                payload if isinstance(payload, dict) else {},
            )
        )
    return events


def parse_iso_ms(text):
    if not isinstance(text, str):
        return None
    try:
        return datetime.fromisoformat(text).timestamp() * 1000
    except ValueError:
        return None


def app_index(rows):
    """Index the app flight recorder by batch id (see FlightRecorder categories)."""
    batches, frames = {}, {}
    for row in rows:
        data = row.get("data")
        if not isinstance(data, dict):
            continue
        when = parse_iso_ms(row.get("ts"))
        key = (row.get("cat"), row.get("event"))
        if key == ("action", "batch.execute"):
            payload = data.get("payload")
            batch = payload.get("batch_id") if isinstance(payload, dict) else None
            if batch:
                batches.setdefault(batch, when)
        elif key == ("capture", "frame.sent") and data.get("batch_id"):
            frames.setdefault(data["batch_id"], (when, data))
    return {"batches": batches, "frames": frames}


def tool_label(execute):
    actions = execute.p.get("actions")
    if not isinstance(actions, list) or not actions:
        return "?"
    first = actions[0].get("tool", "?") if isinstance(actions[0], dict) else "?"
    return first if len(actions) == 1 else f"{first}+{len(actions) - 1}"


def first_after(items, index, turn):
    return next((e for e in items if e.i > index and e.turn == turn), None)


def batch_calls(events):
    """Map batch_id to the model tool-call id, from the ``tool.results`` messages."""
    mapping = {}
    for ev in events:
        if ev.name != "tool.results":
            continue
        for result in ev.p.get("results") or []:
            if not isinstance(result, dict):
                continue
            try:
                content = json.loads(result.get("content"))
            except (TypeError, ValueError):
                continue
            if isinstance(content, dict) and content.get("batch_id"):
                mapping.setdefault(content["batch_id"], result.get("tool_call_id"))
    return mapping


def collect(events):
    """First pass: index everything the second pass joins on."""
    ix = {
        "requests": [],
        "responses": [],
        "tools": [],
        "executes": [],
        "frames": [],
        "results": {},
        "posts": {},
        "timeouts": {},
        "req_frame": {},
        "tool_req": {},
    }
    cur_req, cur_frame = {}, {}
    for ev in events:
        if ev.name == "frame.received":
            ix["frames"].append(ev)
            cur_frame[ev.turn] = ev
            batch = ev.p.get("batch_id")
            if ev.p.get("reason") == "post_action" and batch:
                ix["posts"].setdefault(batch, ev)
        elif ev.name == "llm.request":
            ix["requests"].append(ev)
            cur_req[ev.turn] = ev
            ix["req_frame"][ev.i] = cur_frame.get(ev.turn)
        elif ev.name == "llm.response":
            ix["responses"].append(ev)
        elif ev.name == "model.tool":
            ix["tools"].append(ev)
            ix["tool_req"][ev.i] = cur_req.get(ev.turn)
        elif ev.name == "action.execute":
            ix["executes"].append(ev)
        elif ev.name == "action.result" and ev.p.get("batch_id"):
            ix["results"].setdefault(ev.p["batch_id"], ev)
        elif ev.name == "frame.timeout" and ev.p.get("batch_id"):
            ix["timeouts"].setdefault(ev.p["batch_id"], ev)
    return ix


def pair_tools(events, ix):
    """Match each action.execute to its model.tool: by call id, else by order."""
    calls = batch_calls(events)
    by_id = {t.p.get("id"): t for t in ix["tools"] if t.p.get("id")}
    pairs, claimed = {}, set()
    for ex in ix["executes"]:
        tool = by_id.get(calls.get(ex.p.get("batch_id")))
        if tool is not None and tool.i < ex.i:
            pairs[ex.i] = tool
            claimed.add(tool.i)
    for ex in ix["executes"]:
        if ex.i in pairs:
            continue
        for tool in ix["tools"]:
            if tool.turn == ex.turn and tool.i < ex.i and tool.i not in claimed:
                pairs[ex.i] = tool
                claimed.add(tool.i)
                break
    return pairs


def observation_clocks(request, frame):
    """obs_age_ms, transport_ms and the basis used for the age."""
    if request is None or frame is None:
        return None, None, None
    timing = frame.p.get("timing")
    timing = timing if isinstance(timing, dict) else {}
    captured, age = num(timing.get("captured_at_ms")), num(timing.get("frame_age_ms"))
    arrival = diff(request.mono, frame.mono)
    transport = None
    if captured is not None and age is not None:
        transport = diff(frame.mono, captured + age)
    if captured is not None:
        return diff(request.mono, captured), transport, "captured"
    if age is not None and arrival is not None:
        return round(age + arrival, 1), transport, "age"
    return arrival, transport, "arrival"


def build_row(number, ex, ix, pairs, app):
    batch = ex.p.get("batch_id")
    tool = pairs.get(ex.i)
    request = ix["tool_req"].get(tool.i) if tool else None
    frame = ix["req_frame"].get(request.i) if request else None
    result = ix["results"].get(batch)
    post = ix["posts"].get(batch)
    row = {
        "n": number,
        "turn_id": ex.turn,
        "batch_id": batch,
        "tool": tool_label(ex),
        "status": result.p.get("status") if result else None,
    }
    obs, transport, basis = observation_clocks(request, frame)
    row["obs_age_ms"], row["transport_ms"], row["obs_basis"] = obs, transport, basis
    row["infer_ms"] = diff(tool.mono, request.mono) if tool and request else None
    response = first_after(ix["responses"], request.i, ex.turn) if request else None
    row["ttft_ms"] = num(response.p.get("ttft_ms")) if response else None
    row["llm_elapsed_ms"] = num(response.p.get("elapsed_ms")) if response else None
    row["queue_ms"] = diff(ex.mono, tool.mono) if tool else None
    row["exec_ms"] = num(result.p.get("elapsed_ms")) if result else None
    row["dispatch_ms"] = diff(result.mono, tool.mono) if tool and result else None
    settle = num(post.p.get("settle_ms")) if post else None
    if settle is not None:
        row["app_resp_ms"], row["app_resp_basis"] = settle, "settle_ms"
    elif post is not None and result is not None:
        row["app_resp_ms"] = diff(post.mono, result.mono)
        row["app_resp_basis"] = "result_to_frame"
    else:
        row["app_resp_ms"], row["app_resp_basis"] = None, None
    following = first_after(ix["requests"], post.i, ex.turn) if post else None
    row["feedback_ms"] = diff(following.mono, post.mono) if following else None
    row["cycle_ms"] = None
    if request is not None:
        later = first_after(ix["requests"], request.i, ex.turn)
        row["cycle_ms"] = diff(later.mono, request.mono) if later else None
    if post is None:
        row["path"] = "none"
    else:
        row["path"] = "fallback" if post.p.get("fallback") else "push"
    row["settled"] = post.p.get("settled") if post else None
    row["push_timeout"] = batch in ix["timeouts"]
    if app is not None:
        attach_app(row, ex, post, app)
    return row


def attach_app(row, ex, post, app):
    sent = app["batches"].get(row["batch_id"])
    row["ipc_ms"] = diff(sent, ex.ts)
    when, data = app["frames"].get(row["batch_id"], (None, {}))
    row["wire_ms"] = diff(post.ts, when) if post is not None else None
    for key, name in (
        ("compose_ms", "app_compose_ms"),
        ("ax_ms", "app_ax_ms"),
        ("wait_ms", "app_wait_ms"),
    ):
        row[name] = num(data.get(key))


def stats(values):
    values = [v for v in values if v is not None]
    if not values:
        return {"n": 0}
    out = {"n": len(values)}
    for q in PERCENTILES:
        out[f"p{q}"] = round(percentile(values, q), 1)
    out["min"], out["max"] = round(min(values), 1), round(max(values), 1)
    out["mean"] = round(sum(values) / len(values), 1)
    return out


def observation_summary(events, ix):
    reasons, timeouts = {}, {}
    for frame in ix["frames"]:
        reason = frame.p.get("reason", "?")
        reasons[reason] = reasons.get(reason, 0) + 1
    for ev in events:
        if ev.name == "frame.timeout":
            reason = ev.p.get("reason", "?")
            timeouts[reason] = timeouts.get(reason, 0) + 1
    posts = list(ix["posts"].values())
    return {
        "frames_by_reason": dict(sorted(reasons.items())),
        "post_action_pushed": sum(1 for f in posts if not f.p.get("fallback")),
        "post_action_fallback": sum(1 for f in posts if f.p.get("fallback")),
        "post_action_unsettled": sum(1 for f in posts if f.p.get("settled") is False),
        "timeouts_by_reason": dict(sorted(timeouts.items())),
        "llm_requests": len(ix["requests"]),
        "actions_without_result": sum(
            1 for e in ix["executes"] if e.p.get("batch_id") not in ix["results"]
        ),
    }


def analyze(daemon_rows, app_rows=None, skipped=0):
    events = daemon_events(daemon_rows)
    ix = collect(events)
    pairs = pair_tools(events, ix)
    app = app_index(app_rows) if app_rows is not None else None
    rows = [
        build_row(number, ex, ix, pairs, app)
        for number, ex in enumerate(ix["executes"], 1)
    ]
    keys = (*CLOCKS, *EXTRAS, *(APP_EXTRAS if app is not None else ()))
    return {
        "source": {
            "events": len(events),
            "skipped_lines": skipped,
            "app_log": app is not None,
        },
        "actions": rows,
        "summary": {key: stats([r.get(key) for r in rows]) for key in keys},
        "observations": observation_summary(events, ix),
    }


WIDTH = 10


def cell(value, width=WIDTH):
    return f"{'-':>{width}}" if value is None else f"{value:>{width}.1f}"


def footer(report):
    obs, source = report["observations"], report["source"]
    events = f"events={source['events']} skipped_lines={source['skipped_lines']}"
    pushed = f"pushed={obs['post_action_pushed']}"
    fallback = f"fallback={obs['post_action_fallback']}"
    unsettled = f"unsettled={obs['post_action_unsettled']}"
    lines = [
        "",
        f"{events} llm_requests={obs['llm_requests']}",
        f"frames_by_reason={obs['frames_by_reason']}",
        f"post_action {pushed} {fallback} {unsettled}"
        + f" timeouts={obs['timeouts_by_reason']}",
        f"actions_without_result={obs['actions_without_result']}",
    ]
    ttft = report["summary"]["ttft_ms"]
    if ttft.get("n"):
        lines.append(
            f"ttft_ms p50={ttft['p50']} p95={ttft['p95']} (n={ttft['n']}); "
            "infer is tool-call-complete time, ttft is first token"
        )
    if obs["post_action_unsettled"]:
        lines.append(
            "unsettled frames hit settle_ms_max while the screen still animated, "
            "so their app_resp is the cap, not a reaction time"
        )
    return lines


def render(report):
    app = report["source"]["app_log"]
    columns = [*CLOCKS, "cycle_ms", *(("ipc_ms", "app_compose_ms") if app else ())]
    prefix = f"{'#':>3} {'turn':<6} {'tool':<13} {'batch':<8}"
    head = prefix + "".join(f"{c.removesuffix('_ms'):>{WIDTH}}" for c in columns)
    head += f"  {'path':<8}"
    lines = [head, "-" * len(head)]
    for row in report["actions"]:
        line = f"{row['n']:>3} {str(row['turn_id'] or '-')[:6]:<6} "
        line += f"{row['tool'][:13]:<13} {str(row['batch_id'] or '-')[:8]:<8}"
        line += "".join(cell(row.get(c)) for c in columns)
        line += f"  {row['path']:<8}"
        if row["status"] not in (None, "ok"):
            line += f" status={row['status']}"
        lines.append(line)
    lines.append("-" * len(head))
    for label in ("n", "p50", "p95", "max"):
        values = [report["summary"][c].get(label) for c in columns]
        text = "".join(
            f"{v or 0:>{WIDTH}d}" if label == "n" else cell(v) for v in values
        )
        lines.append(f"{label:<{len(prefix)}}{text}")
    return "\n".join([*lines, *footer(report)])


def main(argv=None):
    parser = argparse.ArgumentParser(description="Six-clocks replay of a session log.")
    parser.add_argument("daemon_log", nargs="?", help="daemon.jsonl or session dir")
    parser.add_argument("--app-log", help="matching app flight-recorder JSONL")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    args = parser.parse_args(argv)
    path = Path(args.daemon_log).expanduser() if args.daemon_log else default_log()
    try:
        rows, skipped = load_jsonl(path)
        app_rows = load_jsonl(args.app_log)[0] if args.app_log else None
    except OSError as error:
        print(f"replay: cannot read log: {error}", file=sys.stderr)
        return 2
    report = analyze(rows, app_rows, skipped)
    report["source"]["daemon_log"] = str(path)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"six clocks (ms) for {path}")
        print(render(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
