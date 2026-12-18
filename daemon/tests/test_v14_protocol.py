"""Runtime wire checks in addition to the frozen schema export."""

import json

import pytest
from pydantic import ValidationError

from opendive_daemon.protocol import Incoming, State, encode, parse
from opendive_daemon.state import Halt

from .support import START, envelope, session
from .test_observation import CLICK, DONE, ack, capture, nth, response, scripted


def test_bridge_defaults_and_legacy_omissions():
    _, p = parse(envelope("session.start", **START))
    assert p.hermes_enabled and p.decision_enabled and p.ambient_gate_enabled
    assert p.listening_window_s == 45 and p.decision_model == "typesafe/jev-1.16"
    assert p.hermes_url == "http://127.0.0.1:8642"
    body = json.loads(
        encode(
            "state.changed", state=State.IDLE, previous=State.THINKING, reason="test"
        )
    )["payload"]
    assert set(body) == {"state", "previous", "reason"}
    assert Incoming["presence.update"](hid_idle_s=0).screen_locked is None


@pytest.mark.parametrize(
    ("name", "body"),
    [
        ("session.start", START | {"listening_window_s": -1}),
        ("session.start", START | {"hermes_enabled": "true"}),
        ("session.config_update", {"decision_model": "test"}),
        ("job.steer", {"job_id": "x", "instruction": ""}),
        ("job.cancel", {"job_id": "", "reason": None}),
        ("presence.update", {"hid_idle_s": -1}),
        ("presence.update", {"screen_locked": 0}),
        ("hermes.status", {"available": True, "model": 34}),
        ("job.update", {"job_id": "x", "title": "Y", "status": "done"}),
        (
            "job.update",
            {"job_id": "x", "title": "Y", "status": "running", "progress_pct": 101},
        ),
    ],
)
def test_strict_contract(name, body):
    with pytest.raises(ValidationError):
        if name in Incoming:
            parse(envelope(name, **body))
        else:
            encode(name, **body)


@pytest.mark.anyio
@pytest.mark.parametrize("goal", ["Save as Budget.csv", "Calculate in Calculator"])
async def test_evidence_required(goal):
    router, _ = scripted(response(CLICK), response(DONE))
    s = await session(router, openrouter_api_key="mock")
    try:
        await s.utterance(goal)
        turn = s.task
        await capture(s, 1, "Calculator")
        await ack(s, await s.ws.wait("action.execute"))
        await nth(s, "perception.request_frame", 2)
        with pytest.raises(Halt, match="unverified"):
            await s.tool("task_complete", '{"summary":"Done."}')
        await capture(s, 2, "Calculator")
        await turn
        assert s.outcome.result.code == "ok"
    finally:
        await s.close()
