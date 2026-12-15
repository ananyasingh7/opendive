# ABOUTME: Synthetic-log tests for the six-clocks replay tool (benchmarks/replay.py).
# ABOUTME: Event shapes mirror real daemon.jsonl and app flight-recorder records.
import json
from datetime import UTC, datetime
from pathlib import Path

from benchmarks import replay

EPOCH = 1_800_000_000_000
B1, B2 = "b1000000-0000-4000-8000-000000000001", "b2000000-0000-4000-8000-000000000002"


def event(kind, mono, turn="T1", **payload):
    return {
        "ts": EPOCH + mono,
        "mono_ms": mono,
        "event": kind,
        "turn_id": turn,
        "payload": payload,
    }


def execute(mono, batch, tool="mouse_click", turn="T1"):
    actions = [{"action_id": batch, "tool": tool, "args": {}}]
    return event("action.execute", mono, turn, batch_id=batch, actions=actions)


def tool_results(mono, pairs, turn="T1"):
    results = [
        {"tool_call_id": call, "content": json.dumps({"batch_id": batch})}
        for call, batch in pairs
    ]
    return event("tool.results", mono, turn, results=results)


def chain(base=1000, batch=B1, call="call_1", turn="T1", **post):
    """One full decision cycle with exactly known timings (see asserts below)."""
    frame = {"reason": "turn_start", "timing": {"captured_at_ms": base}}
    frame["timing"]["frame_age_ms"] = 96
    fields = {"reason": "post_action", "batch_id": batch, "settle_ms": 41.5}
    fields |= {"settled": True, "fallback": False} | post
    return [
        event("frame.received", base + 100, turn, **frame),
        event("llm.request", base + 110, turn),
        event("model.tool", base + 910, turn, id=call, name="mouse_click"),
        execute(base + 912, batch, turn=turn),
        event("llm.response", base + 930, turn, ttft_ms=500.0, elapsed_ms=820.0),
        event(
            "action.result",
            base + 990,
            turn,
            batch_id=batch,
            status="ok",
            elapsed_ms=70,
        ),
        tool_results(base + 991, [(call, batch)], turn),
        event("frame.received", base + 1140, turn, **fields),
        event("llm.request", base + 1145, turn),
    ]


def only(rows):
    report = replay.analyze(rows)
    assert len(report["actions"]) == 1
    return report["actions"][0], report


def test_clocks_for_a_pushed_action_are_exact():
    row, report = only(chain())
    assert row["obs_age_ms"] == 110.0  # request 1110 minus captured_at 1000
    assert row["obs_basis"] == "captured"
    assert row["transport_ms"] == 4.0  # frame at 1100 minus (1000 + 96)
    assert row["infer_ms"] == 800.0  # request 1110 to model.tool 1910
    assert row["ttft_ms"] == 500.0
    assert row["queue_ms"] == 2.0
    assert row["exec_ms"] == 70.0
    assert row["dispatch_ms"] == 80.0  # model.tool 1910 to action.result 1990
    assert row["app_resp_ms"] == 41.5
    assert row["app_resp_basis"] == "settle_ms"
    assert row["feedback_ms"] == 5.0  # post frame 2140 to next request 2145
    assert row["cycle_ms"] == 1035.0
    assert row["path"] == "push"
    assert row["settled"] is True
    assert report["summary"]["infer_ms"]["p50"] == 800.0
    assert report["observations"]["post_action_pushed"] == 1


def test_fallback_frame_without_settle_uses_result_to_frame_delay():
    rows = chain(settle_ms=None, fallback=True)
    rows.insert(7, event("frame.timeout", 2000, reason="post_action_push", batch_id=B1))
    row, report = only(rows)
    assert row["app_resp_ms"] == 150.0  # result 1990 to frame 2140
    assert row["app_resp_basis"] == "result_to_frame"
    assert row["path"] == "fallback"
    assert row["push_timeout"] is True
    assert report["observations"]["post_action_fallback"] == 1
    assert report["observations"]["timeouts_by_reason"] == {"post_action_push": 1}


def test_missing_result_and_frame_leave_gaps_instead_of_errors():
    rows = [e for e in chain() if e["event"] not in ("action.result", "tool.results")]
    rows = [e for e in rows if e["payload"].get("reason") != "post_action"]
    row, report = only(rows)
    assert row["dispatch_ms"] is None
    assert row["app_resp_ms"] is None
    assert row["feedback_ms"] is None
    assert row["status"] is None
    assert row["path"] == "none"
    assert row["infer_ms"] == 800.0  # paired by order, no tool.results needed
    assert report["observations"]["actions_without_result"] == 1


def test_tool_call_ids_win_over_arrival_order_for_parallel_calls():
    rows = [
        event("frame.received", 1100, reason="turn_start"),
        event("llm.request", 1110),
        event("model.tool", 1800, id="call_a"),
        event("model.tool", 1900, id="call_b"),
        execute(1905, B2),  # call_b's batch executes first
        execute(1907, B1),
        tool_results(2000, [("call_b", B2), ("call_a", B1)]),
    ]
    report = replay.analyze(rows)
    by_batch = {r["batch_id"]: r for r in report["actions"]}
    assert by_batch[B2]["infer_ms"] == 790.0
    assert by_batch[B1]["infer_ms"] == 690.0


def test_unmapped_calls_pair_in_order_within_the_turn():
    rows = [
        event("llm.request", 1110),
        event("model.tool", 1800, id="x"),
        event("model.tool", 1900, id="y"),
        execute(1905, B1),
        execute(1907, B2),
    ]
    by_batch = {r["batch_id"]: r for r in replay.analyze(rows)["actions"]}
    assert by_batch[B1]["infer_ms"] == 690.0
    assert by_batch[B2]["infer_ms"] == 790.0


def test_turns_do_not_cross_link():
    rows = chain(turn="A")[:-1]  # turn A never makes another request
    rows.append(event("llm.request", 2200, turn="B"))
    row, _ = only(rows)
    assert row["feedback_ms"] is None
    assert row["cycle_ms"] is None


def test_observation_basis_falls_back_when_capture_time_is_missing():
    base = [event("llm.request", 1110), event("model.tool", 1500, id="c")]
    tail = [execute(1501, B1), event("action.result", 1550, batch_id=B1, status="ok")]
    aged = replay.analyze(
        [event("frame.received", 1100, timing={"frame_age_ms": 30}), *base, *tail]
    )["actions"][0]
    assert (aged["obs_basis"], aged["obs_age_ms"]) == ("age", 40.0)
    assert aged["transport_ms"] is None
    bare = replay.analyze([event("frame.received", 1100), *base, *tail])["actions"][0]
    assert (bare["obs_basis"], bare["obs_age_ms"]) == ("arrival", 10.0)
    none = replay.analyze([*base, *tail])["actions"][0]
    assert none["obs_age_ms"] is None and none["obs_basis"] is None


def test_unsettled_post_frames_are_counted():
    report = replay.analyze(chain(settled=False, settle_ms=140.0))
    assert report["observations"]["post_action_unsettled"] == 1
    assert "app_resp is the cap" in replay.render(report)


def test_batches_label_their_extra_actions():
    batch = event("action.execute", 5, batch_id=B1, actions=[{"tool": "scroll"}] * 3)
    assert replay.tool_label(replay.daemon_events([batch])[0]) == "scroll+2"
    assert replay.tool_label(replay.daemon_events([execute(1, B1)])[0]) == "mouse_click"


def test_percentile_interpolates_like_numpy():
    assert replay.percentile([10], 95) == 10
    assert replay.percentile([4, 1, 3, 2], 50) == 2.5
    assert round(replay.percentile(list(range(1, 21)), 95), 2) == 19.05
    assert replay.percentile([], 50) is None
    assert replay.stats([None, None]) == {"n": 0}
    assert replay.stats([1.0, None, 3.0])["p50"] == 2.0


def test_num_rejects_booleans_and_non_finite_values():
    assert replay.num(True) is None
    assert replay.num(float("nan")) is None
    assert replay.num(float("inf")) is None
    assert replay.num("3") is None
    assert replay.num(3) == 3.0


def test_corrupt_and_truncated_lines_are_counted_not_fatal(tmp_path):
    path = tmp_path / "daemon.jsonl"
    good = json.dumps(event("llm.request", 1))
    path.write_text(f"{good}\nnot json\n[1, 2]\n\n" + '{"event": "llm.requ')
    rows, skipped = replay.load_jsonl(path)
    assert len(rows) == 1 and skipped == 3
    assert replay.analyze(rows, skipped=skipped)["source"]["skipped_lines"] == 3


def iso(ms):
    stamp = datetime.fromtimestamp(ms / 1000, UTC)
    return stamp.isoformat(timespec="milliseconds").replace("+00:00", "Z")


def test_app_log_adds_ipc_wire_and_app_side_frame_timings():
    rows = chain()
    sent = EPOCH + 1912 + 6  # app logs batch.execute 6 ms after the daemon sent it
    post_ts = EPOCH + 2140
    app = [
        {
            "cat": "action",
            "event": "batch.execute",
            "ts": iso(sent),
            "data": {"payload": {"batch_id": B1}},
        },
        {
            "cat": "capture",
            "event": "frame.sent",
            "ts": iso(post_ts - 3),
            "data": {
                "batch_id": B1,
                "compose_ms": 4.5,
                "ax_ms": 1.5,
                "wait_ms": 20.0,
            },
        },
        {"cat": "x", "event": "noise", "data": "not a dict"},
    ]
    report = replay.analyze(rows, app)
    row = report["actions"][0]
    assert row["ipc_ms"] == 6.0
    assert row["wire_ms"] == 3.0
    assert (row["app_compose_ms"], row["app_ax_ms"], row["app_wait_ms"]) == (
        4.5,
        1.5,
        20.0,
    )
    assert report["summary"]["ipc_ms"]["p50"] == 6.0
    assert "ipc" in replay.render(report)
    plain = replay.analyze(rows)["actions"][0]
    assert "ipc_ms" not in plain


def test_cli_prints_table_json_and_accepts_a_session_directory(tmp_path, capsys):
    session = tmp_path / "20261215_000000_session"
    session.mkdir()
    log = session / "daemon.jsonl"
    log.write_text("\n".join(json.dumps(e) for e in chain()) + "\n")

    assert replay.main([str(log)]) == 0
    text = capsys.readouterr().out
    for clock in ("obs_age", "transport", "infer", "dispatch", "app_resp", "feedback"):
        assert clock in text
    assert "p50" in text and "p95" in text and "mouse_click" in text

    assert replay.main([str(session), "--json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["actions"][0]["infer_ms"] == 800.0
    assert report["source"]["daemon_log"] == str(session)
    assert set(replay.CLOCKS) <= set(report["summary"])


def test_cli_reports_unreadable_logs_without_a_traceback(tmp_path, capsys):
    assert replay.main([str(tmp_path / "missing.jsonl")]) == 2
    assert "cannot read log" in capsys.readouterr().err


def test_cli_never_modifies_the_log(tmp_path):
    log = tmp_path / "daemon.jsonl"
    log.write_text("\n".join(json.dumps(e) for e in chain()) + "\n")
    before = (log.read_bytes(), log.stat().st_mtime_ns)
    replay.main([str(log), "--json"])
    assert (log.read_bytes(), log.stat().st_mtime_ns) == before


def test_default_log_follows_the_recorder_root(monkeypatch, tmp_path):
    monkeypatch.setenv("OPENDIVE_LOG_DIR", str(tmp_path))
    assert replay.default_log() == Path(tmp_path) / "latest-daemon" / "daemon.jsonl"
