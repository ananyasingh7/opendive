import json
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pytest

from benchmarks.outcomes import report, runner
from benchmarks.outcomes.cases import fixture, load_cases, validate_cases
from benchmarks.outcomes.graders.application import (
    EvidenceUnavailable,
    grade_application,
    grade_checks,
)
from benchmarks.outcomes.metrics import (
    Outcome,
    Telemetry,
    aggregate,
    outcome_label,
    telemetry_from_log,
)


def case(id_, seed=31):
    return next(c for c in load_cases(seed=seed) if c.id == id_)


def test_seeded_suites_have_stable_parameters():
    cases = load_cases(seed=4)
    assert len(cases) == len({c.id for c in cases}) == 35
    assert len(load_cases("freeform", seed=4)) == 15
    assert len(load_cases("multiapp", seed=4)) == 20
    assert len({c.app for c in load_cases("multiapp")}) == 6
    assert load_cases("freeform", "advanced", seed=4) == [
        c for c in cases if c.app == "Freeform" and c.tier == "advanced"
    ]
    assert load_cases(seed=4) == cases
    assert case("calc-arithmetic", 4).expected != case("calc-arithmetic", 5).expected
    assert case("notes-checklist", 4).expected != case("notes-checklist", 5).expected


def test_fixture_cleanup_even_after_exception(tmp_path):
    task = case("finder-move")
    with (
        pytest.raises(RuntimeError, match="setup stopped"),
        fixture(task, parent=tmp_path) as data,
    ):
        assert task.seed_files
        assert data.scope.startswith("[OpenDive Bench] opendive-bench-")
        assert all(
            (data.path / name).read_bytes() == raw
            for name, raw in task.seed_files.items()
        )
        assert all((data.path / name).is_dir() for name in task.seed_dirs)
        assert str(data.path) in data.prompt(task)
        raise RuntimeError("setup stopped")
    assert not data.path.exists()
    assert not list(tmp_path.iterdir())


def test_fixture_rejects_path_escape():
    with pytest.raises(ValueError, match="Unsafe fixture"):
        validate_cases([replace(case("finder-move"), seed_files={"../escape": b"x"})])


def test_finder_requires_a_move_with_original_contents(tmp_path):
    task = case("finder-move")
    source = next(iter(task.seed_files))
    destination = next(iter(task.expected["files"]))
    with fixture(task, parent=tmp_path) as data:
        src, dst = data.path / source, data.path / destination
        dst.write_bytes(src.read_bytes())
        assert grade_application(task, data.path).score == 0.5
        src.unlink()
        assert grade_application(task, data.path).complete
        dst.write_bytes(b"changed")
        assert not grade_application(task, data.path).complete
        dst.unlink()
        dst.symlink_to(tmp_path / "outside")
        with pytest.raises(EvidenceUnavailable, match="Symbolic link"):
            grade_application(task, data.path)


def test_textedit_checks_exact_saved_text_and_original(tmp_path):
    task = case("textedit-save-copy")
    with fixture(task, parent=tmp_path) as data:
        path = data.path / task.expected["path"]
        path.write_text(task.expected["exact"] + "\n")
        assert grade_application(task, data.path).complete
        (data.path / task.expected["preserve"][0]).write_text("overwritten")
        assert not grade_application(task, data.path).complete


def test_textedit_checks_order_and_formatting_of_bullets(tmp_path, monkeypatch):
    task = case("textedit-bullets")
    with fixture(task, parent=tmp_path) as data:
        path = data.path / task.expected["path"]
        path.write_bytes(b"{\\rtf1 fake}")
        title, items = task.expected["title"], task.expected["bullets"]
        text = (title + "\n" + "\n".join(f"• {item}" for item in items)).encode()
        monkeypatch.setattr(
            "benchmarks.outcomes.graders.application.subprocess.run",
            lambda *_args, **_kwargs: SimpleNamespace(stdout=text),
        )
        assert grade_application(task, data.path).complete
        text = (title + "\n" + "\n".join(items)).encode()
        assert not grade_application(task, data.path).complete
        path.write_text("plain text disguised as RTF")
        assert not grade_application(task, data.path).complete


def test_calculator_uses_read_display_and_locale(tmp_path):
    task = replace(case("calc-percent"), expected={"value": 1234.5})
    state = {"value": "1.234,5", "decimal_separator": ",", "grouping_separator": "."}
    assert grade_application(task, tmp_path, state).complete
    assert grade_application(task, tmp_path, {"value": "Error"}).score == 0
    with pytest.raises(EvidenceUnavailable, match="display"):
        grade_application(task, tmp_path)


def test_notes_requires_native_checklist_and_only_requested_item_checked(tmp_path):
    task = case("notes-toggle")
    expected = task.expected
    items = [
        {"text": text, "checked": text in expected["checked"]}
        for text in expected["items"]
    ]
    note = {"title": expected["title"], "checklist": items}
    assert grade_application(task, tmp_path, {"notes": [note]}).complete
    items[0]["checked"] = True
    assert not grade_application(task, tmp_path, {"notes": [note]}).complete
    with pytest.raises(EvidenceUnavailable, match="checklist"):
        grade_application(task, tmp_path, {"notes": [{"title": expected["title"]}]})
    html = runner.ChecklistHTML()
    html.feed(
        '<ul class="Apple-checklist"><li>A</li><li class="Apple-checklist-checked">B</li></ul>'
    )
    assert html.items == [
        {"text": "A", "checked": False},
        {"text": "B", "checked": True},
    ]


def test_calendar_requires_saved_interval_uid_and_no_duplicate(tmp_path):
    task = case("calendar-move")
    event = {key: task.expected[key] for key in ("title", "start", "end")}
    event |= {"id": "original", "all_day": False}
    state = {"events": [event], "seed_event_id": "original", "duplicates_outside": 0}
    assert grade_application(task, tmp_path, state).complete
    assert not grade_application(
        task, tmp_path, state | {"events": [event, event]}
    ).complete
    assert not grade_application(
        task, tmp_path, state | {"duplicates_outside": 1}
    ).complete
    assert not grade_application(
        task, tmp_path, state | {"seed_event_id": "replaced"}
    ).complete
    event["all_day"] = True
    assert not grade_application(task, tmp_path, state).complete


def test_preview_uses_saved_annotation_geometry_and_pixel_diff(tmp_path):
    task = case("preview-composite")
    with fixture(task, parent=tmp_path) as data:
        assert not grade_application(task, data.path).complete
        path = data.path / task.expected["path"]
        path.write_bytes(path.read_bytes() + b"\n% simulated PDF save\n")
        state = {
            "changed_pixel_ratio": 0.045,
            "annotations": [
                {"kind": "Square", "bounds": (0.2, 0.50, 0.25, 0.20)},
                {"kind": "Circle", "bounds": (0.55, 0.50, 0.20, 0.20)},
                {
                    "kind": "FreeText",
                    "text": task.expected["text"][0],
                    "bounds": (0.3, 0.29, 0.4, 0.08),
                },
            ],
        }
        assert grade_application(task, data.path, state).complete
        assert not grade_application(
            task, data.path, state | {"changed_pixel_ratio": 0}
        ).complete
        with pytest.raises(EvidenceUnavailable, match="inspected"):
            grade_application(task, data.path)


def test_freeform_passes_fixture_spec_to_image_grader(tmp_path, monkeypatch):
    task = case("freeform-clock-time")
    image = tmp_path / "final.png"
    image.write_bytes(b"placeholder")
    called = []

    def grade(path, spec):
        called.append((path, spec))
        return {"score": 1, "complete": True, "checks": {"time": True}}

    monkeypatch.setattr(
        "benchmarks.outcomes.graders.application.image_adapter", lambda _name: grade
    )
    assert grade_application(task, tmp_path, {"image": str(image)}).complete
    assert called[0][0] == image
    assert called[0][1]["time"] == task.expected["time"]


def _row(event, ms, **payload):
    return {"event": event, "turn_id": "test", "mono_ms": ms, "payload": payload}


def _outbound(kind, identity, ms, **payload):
    return _row("ipc.out", ms, type=kind, id=identity, payload=payload)


def _receipt(row):
    return {"cat": "ipc", "event": "recv", "data": {"envelope": row["payload"]}}


def test_metrics_match_monotonic_clocks_and_count_usage_once():
    rows = [
        _row(
            "frame.received",
            20,
            frame_id="initial",
            timing={"captured_at_ms": 5, "frame_age_ms": 13, "bytes": 200},
        ),
        _row("frame.saved", 21, frame_id="initial", timing={"bytes": 200}),
        _row("llm.request", 25, request_bytes=800),
        _row("model.tool", 50, id="c1", name="mouse_click", arguments={}),
        _row("action.execute", 55, batch_id="b1", actions=[{"tool": "mouse_click"}]),
        _row("action.result", 72, batch_id="b1", status="error", completed_count=0),
        _row(
            "frame.received",
            80,
            frame_id="final",
            batch_id="b1",
            reason="post_action",
            settle_ms=8,
            timing={"bytes": 210},
        ),
        _row(
            "llm.response",
            82,
            cost_usd=0,
            usage={"prompt_tokens": 30, "completion_tokens": 5},
        ),
        _row("llm.request", 85, request_bytes=900),
        _row(
            "model.tool",
            93,
            id="c2",
            name="task_complete",
            arguments={"summary": "Done."},
        ),
        _row(
            "llm.response",
            95,
            usage={"prompt_tokens": 35, "completion_tokens": 6, "cost": 0.002},
        ),
        _row("turn.end", 100, reason="task_complete", elapsed_ms=95, dispatched=1),
    ]
    t = telemetry_from_log(rows)
    assert (t.actions, t.assessed_actions, t.ineffective_actions) == (1, 1, 1)
    assert (t.request_bytes, t.frame_bytes, t.prompt_tokens, t.completion_tokens) == (
        1700,
        410,
        65,
        11,
    )
    assert (t.model_calls, t.usage_samples, t.cost_samples, t.cost_usd) == (
        2,
        2,
        2,
        0.002,
    )
    assert t.clocks["infer_ms"] == [25]
    assert t.clocks["obs_age_ms"] == [20]
    assert t.communication == "success"
    t = telemetry_from_log(
        [
            rows[-3]
            | {
                "payload": {
                    "name": "task_complete",
                    "arguments": {"summary": "I couldn't finish."},
                }
            },
            rows[-1],
        ]
    )
    assert t.communication == "blocker"


def test_outcomes_distinguish_false_success_silence_and_missing_evidence():
    bad = grade_checks({"saved": True, "correct": False})
    yes = grade_checks({"saved": True})
    out = [
        Outcome("a", "Finder", "basic", yes),
        Outcome("b", "Finder", "basic", bad, Telemetry(communication="success")),
        Outcome("c", "Finder", "basic", bad),
        Outcome("d", "Finder", "basic", error="missing recorder"),
    ]
    summary = aggregate(out)
    assert summary["completion_rate"] == pytest.approx(1 / 3)
    assert summary["coverage_completion_rate"] == 0.25
    assert (
        summary["false_success_rate"]
        == summary["silent_failure_rate"]
        == pytest.approx(1 / 3)
    )
    assert summary["partial_score"] == pytest.approx(2 / 3)
    assert summary["ineffective_action_ratio"] is None
    assert summary["six_clocks_ms"]["infer_ms"] == {"n": 0}


@pytest.mark.parametrize(
    ("reason", "status", "code", "message"),
    [
        ("cancelled mouse_move", "interrupted", "user_override", "You took control."),
        (
            "cancelled user_hotkey",
            "cancelled",
            "user_override",
            "Stopped at your request.",
        ),
        (
            "loop_detected",
            "blocked",
            "loop_detected",
            "I stopped after repeating the same action.",
        ),
    ],
)
def test_structured_outcomes_distinguish_reported_stops(reason, status, code, message):
    outbound = _outbound(
        "turn.outcome",
        "outcome",
        31,
        turn_id="test",
        status=status,
        code=code,
        message=message,
    )
    terminal = _row("turn.end", 30, reason=reason)
    # The daemon may advance its recorder context before publishing this outcome.
    wire_only = telemetry_from_log([terminal, outbound | {"turn_id": "next"}])
    delivered = telemetry_from_log([terminal, outbound], [_receipt(outbound)])
    for telemetry in (wire_only, delivered):
        assert (
            telemetry.outcome_status,
            telemetry.outcome_code,
            telemetry.communication,
        ) == (status, code, "blocker")
        grade = grade_checks({"artifact exists": False})
        result = Outcome("clock", "Freeform", "advanced", grade, telemetry)
        assert outcome_label(result) == status
        summary = aggregate([result])
        assert summary[status] == 1
        assert summary["silent_failure"] == 0
        assert summary["completion_rate"] == 0


@pytest.mark.parametrize(
    ("kind", "payload"),
    [
        (
            "state.changed",
            {
                "state": "LISTENING",
                "message": "I stopped after repeating the same action.",
            },
        ),
        (
            "transcript.append",
            {"role": "tool", "text": "I stopped after repeating the same action."},
        ),
    ],
)
def test_terminal_explanation_can_be_correlated_to_an_app_receipt(kind, payload):
    rows = [
        _row("turn.end", 30, reason="loop_detected"),
        _outbound(kind, "message", 31, **payload),
    ]
    assert telemetry_from_log(rows, [_receipt(rows[-1])]).communication == "blocker"
    assert telemetry_from_log(rows, []).communication == "none"


def test_legacy_state_can_produce_a_visible_app_explanation():
    state = _outbound(
        "state.changed", "state", 31, state="LISTENING", reason="loop_detected"
    )
    notice = {
        "cat": "turn",
        "event": "end",
        "data": {
            "shown": True,
            "reason": "loop_detected",
            "text": "I got stuck repeating an action.",
        },
    }
    rows = [_row("turn.end", 30, reason="loop_detected"), state]
    assert (
        telemetry_from_log(rows, [_receipt(state), notice]).communication == "blocker"
    )
    assert telemetry_from_log(rows, [notice, _receipt(state)]).communication == "none"


def test_bare_end_is_silent_despite_another_turn_and_progress_messages():
    progress = _outbound(
        "transcript.append", "progress", 29, role="tool", text="Checking the result…"
    )
    other = _outbound(
        "turn.outcome",
        "outcome",
        31,
        turn_id="other",
        status="blocked",
        code="loop_detected",
        message="Stopped.",
    )
    no_message = _outbound("state.changed", "state", 32, state="LISTENING")
    terminal = _row("turn.end", 30, reason="action_limit")
    metrics = telemetry_from_log(
        [progress, terminal, other, no_message],
        [_receipt(row) for row in (progress, other, no_message)],
    )
    grade = grade_checks({"artifact exists": False})
    result = Outcome("clock", "Freeform", "advanced", grade, metrics)
    assert metrics.outcome_status is None and metrics.communication == "none"
    assert outcome_label(result) == "silent failure"
    assert aggregate([result])["silent_failure"] == 1
    assert telemetry_from_log([terminal]).communication == "none"


@pytest.mark.parametrize("deliver_state", [True, False])
def test_terminal_delivery_wait_is_correlated_and_bounded(
    tmp_path, monkeypatch, deliver_state
):
    daemon, app = tmp_path / "daemon.jsonl", tmp_path / "app.jsonl"
    outcome = _outbound(
        "turn.outcome",
        "correct",
        31,
        turn_id="test",
        status="blocked",
        message="Stopped.",
    )
    state = _outbound(
        "state.changed", "terminal-state", 32, state="LISTENING", message="Stopped."
    )
    other = _outbound(
        "turn.outcome",
        "wrong",
        32,
        turn_id="other",
        status="blocked",
        message="Stopped.",
    )
    fake_time = 0.0

    def append(path, *rows):
        with path.open("a") as handle:
            handle.writelines(json.dumps(row) + "\n" for row in rows)

    def sleep(seconds):
        nonlocal fake_time
        fake_time += seconds
        tick = round(fake_time * 1000)
        if tick == 25:
            append(daemon, outcome | {"turn_id": "next"}, state)
            append(app, _receipt(other))
        elif tick == 50:
            append(app, _receipt(outcome))
        elif tick == 75 and deliver_state:
            append(app, _receipt(state))

    append(
        daemon,
        _row("turn.start", 0, text="prompt"),
        _row("turn.end", 30, reason="loop_detected"),
    )
    monkeypatch.setattr(
        runner, "time", SimpleNamespace(monotonic=lambda: fake_time, sleep=sleep)
    )
    runner._wait_for_turn_delivery(
        SimpleNamespace(poll=lambda: None), daemon, app, "prompt", "test"
    )
    assert fake_time == pytest.approx(0.075 if deliver_state else 0.5)


def test_report_and_case_lifecycle_with_fake_transport(tmp_path, monkeypatch):
    monkeypatch.setattr(report, "ARTIFACT_ROOT", tmp_path / "reports")
    run = report.new_run()
    task = case("finder-nested")
    called = []

    class Driver:
        def setup(self, _task, data, _directory):
            called.append(("setup", data.path))
            return {"fixture": "token"}

        def turns(self, _task, data, directory, token, prompt):
            assert token == {"fixture": "token"}
            (data.path / task.expected["dirs"][0]).mkdir(parents=True)
            path = directory / "daemon.jsonl"
            events = [
                _row("turn.start", 0, text=prompt),
                _row("turn.end", 40, reason="task_complete", elapsed_ms=40),
            ]
            path.write_text("".join(json.dumps(row) + "\n" for row in events))
            return {"daemon_log": str(path), "turn_id": "test"}

        def snapshot(self, *_):
            return {}

        def teardown(self, _task, data, _directory, _token):
            called.append(("teardown", data.path))

    result = runner.run_case(Driver(), task, run / task.id)
    assert result.grade.complete
    assert [name for name, _ in called] == ["setup", "teardown"]
    assert not called[0][1].exists()
    text = report.write_report(run, [result], seed=31, suite="multiapp")
    assert "## Six Clocks" in text
    assert json.loads((run / "report.json").read_text())["overall"]["complete"] == 1
    with pytest.raises(ValueError, match="Report directory"):
        report.write_report(tmp_path, [])


def test_setup_failure_still_tears_down_and_never_runs_turn(tmp_path):
    task = case("notes-create")
    called = []

    def setup(_task, data, _directory):
        called.append(data.path)
        raise runner.HarnessError("setup failed")

    def teardown(_task, data, _directory, token):
        assert data.path == called[0]
        assert token == {}
        raise runner.HarnessError("manual cleanup required")

    driver = SimpleNamespace(setup=setup, teardown=teardown)
    result = runner.run_case(driver, task, tmp_path / task.id)
    assert result.grade is None and result.error == "setup failed"
    assert result.cleanup_error == "manual cleanup required"
    assert called and not called[0].exists()


def test_dry_run_cli_does_not_construct_live_driver(capsys, monkeypatch):
    def unexpected(*_args, **_kwargs):
        pytest.fail("Dry-run attempted to construct a live driver")

    monkeypatch.setattr(runner, "MacDriver", unexpected)
    assert (
        runner.main(
            ["--suite", "multiapp", "--tier", "basic", "--dry-run", "--no-skills"]
        )
        == 0
    )
    assert "no GUI operations" in capsys.readouterr().out
    with pytest.raises(SystemExit, match="2"):
        runner.main(["--suite", "multiapp", "--case", "absent", "--dry-run"])
    with pytest.raises(SystemExit, match="2"):
        runner.main(["--suite", "multiapp", "--live"])


def test_external_artifact_paths_stay_in_case_directory(tmp_path):
    directory = tmp_path / "case"
    directory.mkdir()
    assert runner.artifact_path(directory, "result.png") == directory / "result.png"
    with pytest.raises(runner.HarnessError, match="outside"):
        runner.artifact_path(directory, Path("/tmp/outside.png"))
    (directory / "escape").symlink_to(tmp_path)
    with pytest.raises(EvidenceUnavailable):
        runner.artifact_path(directory, "escape/result.png")


def test_textedit_quits_without_saving_before_opening_fixture(tmp_path, monkeypatch):
    task = case("textedit-replace")
    driver = object.__new__(runner.MacDriver)
    calls = []
    monkeypatch.setattr(runner, "_run", calls.append)
    monkeypatch.setattr(runner.time, "sleep", lambda _: None)

    def process_gone(command, **_):
        calls.append(command)
        return SimpleNamespace(returncode=1)

    monkeypatch.setattr(runner.subprocess, "run", process_gone)
    with fixture(task, parent=tmp_path) as data:
        assert driver.setup(task, data, tmp_path) == {}
        assert calls == [
            [
                "/usr/bin/osascript",
                "-e",
                'tell application "TextEdit" to quit saving no',
            ],
            ["/usr/bin/pgrep", "-x", "TextEdit"],
            [
                "/usr/bin/open",
                "-F",
                "-b",
                "com.apple.TextEdit",
                str(data.path / task.open_file),
            ],
        ]


@pytest.mark.parametrize(
    ("case_id", "mode", "state"),
    [
        ("calc-arithmetic", "clear", {"value": "0", "error": False}),
        ("calc-percent", "clear", {"value": "0", "error": False}),
        ("calc-recover", "error", {"value": "Undefined", "error": True}),
    ],
)
def test_calculator_fixture_validates_native_display_state(
    tmp_path, monkeypatch, case_id, mode, state
):
    task = case(case_id)
    driver = object.__new__(runner.MacDriver)
    monkeypatch.setattr(driver, "_restart_app", lambda *_: None)
    monkeypatch.setattr(runner, "_run", lambda *_: None)

    def native(op, bundle, requested):
        assert (op, bundle, requested) == ("calc-setup", "com.apple.calculator", mode)
        return state

    monkeypatch.setattr(driver, "native_json", native)
    with fixture(task, parent=tmp_path) as data:
        assert driver.setup(task, data, tmp_path) == {}
        state = {"value": "0", "error": mode == "clear"}
        with pytest.raises(runner.HarnessError, match="Calculator"):
            driver.setup(task, data, tmp_path)


def test_freeform_lifecycle_uses_exact_fixture_title_and_surfaces_cleanup_failure(
    tmp_path, monkeypatch
):
    task = case("freeform-circle")
    driver = object.__new__(runner.MacDriver)
    bundle = "com.apple.freeform"
    calls = []
    monkeypatch.setattr(driver, "_restart_app", lambda *_: None)
    monkeypatch.setattr(driver, "_front", lambda *_: None)
    monkeypatch.setattr(runner, "_run", lambda *_: None)
    monkeypatch.setattr(
        driver,
        "native_json",
        lambda *args, **_: calls.append(args) or {"title": "Untitled 12"},
    )
    monkeypatch.setattr(driver, "native", lambda *args, **_: calls.append(args))
    with fixture(task, parent=tmp_path) as data:
        token = driver.setup(task, data, tmp_path)
        assert token == {"board": data.scope}
        assert json.loads((tmp_path / "board-setup.json").read_text()) == {
            "title": "Untitled 12",
            "intended_title": data.scope,
        }
        driver.teardown(task, data, tmp_path, token)
        assert calls == [
            ("board-create", bundle),
            ("board-rename", bundle, "Untitled 12", data.scope),
            ("board-delete", bundle, data.scope),
        ]

        def fail(*args, **_):
            assert args == ("board-delete", bundle, data.scope)
            raise runner.HarnessError("deletion not verified")

        monkeypatch.setattr(driver, "native", fail)
        with pytest.raises(runner.HarnessError, match="deletion not verified"):
            driver.teardown(task, data, tmp_path, token)


def test_cleanup_cli_requires_exact_benchmark_titles_before_gui_work(monkeypatch):
    calls = []
    monkeypatch.setattr(runner.sys, "platform", "darwin")
    monkeypatch.setattr(runner, "_cleanup_bench_boards", calls.append)
    title = "[OpenDive Bench] opendive-bench-test_1"
    for unsafe in ("Untitled 12", "[OpenDive Bench]", title + "\n", title + "*"):
        with pytest.raises(SystemExit, match="2"):
            runner.main(["--cleanup-bench-boards", title, unsafe])
    assert calls == []
    assert runner.main(["--cleanup-bench-boards", title]) == 0
    assert calls == [[title]]
