"""Only complete, unambiguous commands may avoid the planner."""

import asyncio

import pytest

from benchmarks import cross_app, reactive_plan
from opendive_daemon import instant
from opendive_daemon.protocol import State

from .support import emit, session
from .test_live_regressions import wait_audio
from .test_observation import ack, nth, response, scripted


@pytest.mark.parametrize(
    "text,expected",
    [
        ("Please scroll up.", -500),
        ("scroll down 3", 300),
        ("scroll up 20", -2000),
        ("Hey OpenDive, can you please page down?", ["pagedown"]),
        ("page up", ["pageup"]),
        ("scroll to top", ["cmd", "up"]),
        ("scroll to bottom", ["cmd", "down"]),
        ("next tab", ["ctrl", "tab"]),
        ("previous tab", ["ctrl", "shift", "tab"]),
        ("zoom in", ["cmd", "="]),
        ("zoom out", ["cmd", "-"]),
        ("zoom reset", ["cmd", "0"]),
        ("press escape", ["escape"]),
        ("press enter", ["return"]),
        ("press cmd+c", ["cmd", "c"]),
        ("press command + v", ["cmd", "v"]),
        ("press cmd+z", ["cmd", "z"]),
        ("press cmd+t", ["cmd", "t"]),
        ("press cmd+w", ["cmd", "w"]),
        ("Open Calendar", "Calendar"),
        ("open the calendar app.", "Calendar"),
        ("open Google Chrome", "Google Chrome"),
        ("open Visual Studio Code", "Visual Studio Code"),
    ],
)
def test_positive(text, expected):
    c = instant.parse(text)
    assert c
    if isinstance(expected, list):
        assert c.tool == "key_press" and c.args.keys == expected
    elif isinstance(expected, int):
        assert c.tool == "scroll" and c.args.dy == expected and not c.args.dx
    else:
        assert c.tool == "focus_app" and c.args.app_name == expected


@pytest.mark.parametrize(
    "text",
    [
        "",
        "again",
        "a little more",
        "scroll",
        "scroll to",
        "scroll now",
        "scroll up -1",
        "scroll up 0",
        "scroll down 3.5",
        "scroll down 100000",
        "scroll down more",
        "scroll up then press enter",
        "scroll to top of page",
        "page down twice",
        "page up to title",
        "scroll in Finder",
        "open",
        "open app",
        "open the app",
        "open file",
        "open it",
        "open a new tab",
        "open /Applications",
        "open report.pdf",
        "open https://example.com",
        "open Safari; quit",
        "open Safari\npress enter",
        "open Safari and Finder",
        "open the settings and turn on dark mode",
        "open Calendar then create an event",
        "open Safari in private",
        "open Chrome to search",
        "open Notes for me",
        "open About",
        "open Search",
        "open Find",
        "open Create",
        "open Send",
        "open Show",
        "open Check",
        "open Tell",
        "open What",
        "open How",
        "open Click",
        "open Type",
        "open Calendar again",
        "do not open Calendar",
        "zoom into page",
        "next tab please",
        "click",
        "type hi",
        "press",
        "press cmd",
        "press cmd+cmd+c",
        "press x+y",
        "press cmd+c cmd+v",
        "press cmd++v",
        "press cmd+v and send",
        "press escape twice",
        "press cmd + ?",
        "how do I open Chrome?",
        "can you show me the stock market",
        "please open this link",
    ],
)
def test_negative(text):
    assert instant.parse(text) is None


def benchmark_cases(monkeypatch, frame):
    # Use the suites' real task definitions without Pillow, network or images.
    monkeypatch.setattr(cross_app, "scene", lambda *args: frame)
    monkeypatch.setattr(reactive_plan, "board", lambda: frame)
    monkeypatch.setattr(
        reactive_plan,
        "synthetic_calendar",
        lambda: (
            "Click once on the 17 in the small April 2026 calendar in the sidebar.",
            frame,
        ),
    )
    return reactive_plan.suite()


def test_no_instant_matches_in_any_benchmark(monkeypatch):
    plan, cross = benchmark_cases(monkeypatch, None)
    for suite, total in ((cross, 36), (plan, 20)):
        prompts = [x[0] for x in suite.values()] * 2
        assert len(prompts) == total
        assert [p for p in prompts if instant.parse(p)] == []


@pytest.mark.anyio
async def test_local_ack_repeat_and_expiry_without_api_key(monkeypatch):
    clock = 100
    monkeypatch.setattr(instant, "monotonic", lambda: clock)
    monkeypatch.setattr("opendive_daemon.state.monotonic", lambda: clock)
    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        for i, cmd in enumerate(["scroll down 3", "again", "a little more"], 1):
            await emit(s, "user.text_input", text=cmd)
            task = s.task
            batch = await nth(s, "action.execute", i)
            assert batch["actions"][0]["args"] == {"dx": 0, "dy": 300}
            assert not s.ws.get("perception.request_frame")
            await ack(s, batch)
            await task
            assert s.state == State.LISTENING
            if i == 1:
                await wait_audio(s, 2)
                await emit(s, "session.config_update", tts_enabled=False)
            clock += 15
        assert len(s.ws.audio) == 2
        clock += 0.01
        await s.utterance("again")
        assert len(s.ws.get("action.execute")) == 3
        assert "API key" in s.ws.get("transcript.append")[-1]["text"]
    finally:
        await s.close()


@pytest.mark.anyio
async def test_mode_shortcuts_and_normal_fallback():
    router, requests = scripted(response(("speak", {"text": "Use the shortcut."})))
    s = await session(router, openrouter_api_key="mock")
    try:
        for chord in ("cmd+m", "cmd+h", "cmd+q", "cmd+opt+w", "cmd+option+m"):
            await s.utterance("press " + chord)
            await asyncio.wait_for(s.task, 1)
            assert "Blocked" in s.ws.get("transcript.append")[-1]["text"]
        await emit(s, "session.config_update", mode="guide")
        await s.utterance("scroll down")
        await s.ws.wait("perception.request_frame")
        assert not s.ws.get("action.execute") and not requests
    finally:
        await s.close()


@pytest.mark.anyio
async def test_failed_scroll_not_repeatable():
    s = await session()
    try:
        await s.utterance("scroll down")
        task = s.task
        await ack(s, await s.ws.wait("action.execute"), "error", "unavailable", 0)
        await task
        assert s.last_scroll is None
        assert s.ws.get("state.changed")[-1]["reason"] == "instant_failed"
    finally:
        await s.close()


@pytest.mark.anyio
async def test_final_voice_launch_records_hit_without_model(isolated_recorder):
    import json
    from unittest.mock import AsyncMock

    s = await session()
    try:
        s.voice.warm(True)
        await s.voice.loading
        s.voice.models["stt"].infer = AsyncMock(return_value=b"Please open Calendar.")
        await s.voice.transcribe(bytes(1024))
        task = s.task
        b = await s.ws.wait("action.execute")
        assert b["actions"][0]["args"] == {"app_name": "Calendar"}
        await ack(s, b)
        await task
        assert not s.ws.get("perception.request_frame")
        await wait_audio(s, 2)
    finally:
        await s.close()
    path = isolated_recorder / "latest-daemon" / "daemon.jsonl"
    events = [json.loads(line)["event"] for line in path.read_text().splitlines()]
    assert events.count("instant.hit") == 1 and "llm.request" not in events
