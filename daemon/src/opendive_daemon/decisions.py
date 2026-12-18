"""One bounded, text-only routing judgment per non-local request."""

import asyncio
import json
import math
import os
import re
from dataclasses import dataclass
from time import monotonic
from typing import get_args

import httpx

from .protocol import DecisionRoute

URL = "https://openrouter.ai/api/v1/decisions"
DEFAULT_MODEL = "typesafe/jev-1.16"
STOP = re.compile(
    r"(?i)^(?:hey )?(?:open\s*dive[,\s]+)?(?:please )?(stop|cancel|never\s*mind|halt|quiet)(?: please)?[.!?]*$"
)
WAKE = re.compile(r"(?i)^(?:hey )?open\s*dive[,\s]+")
QUESTIONS = {
    "addressed_to_assistant": {
        "type": "noul",
        "instructions": "The user is speaking directly to OpenDive, not another person, background media or themselves.",
    },
    "route": {
        "type": "choice",
        "instructions": "Choose foreground Mac control, independent background research/work, a draft using current screen, update or cancel an existing job, or a short direct answer. Default to screen_gui for app actions.",
        "criteria": dict.fromkeys(get_args(DecisionRoute)),
    },
    "needs_screen_context": {
        "type": "noul",
        "instructions": "The task needs current window text.",
    },
    "insert_into_active_app": {
        "type": "noul",
        "instructions": "The user explicitly asks to insert the generated draft into the current app.",
    },
}


@dataclass(frozen=True)
class Decision:
    route: str = "screen_gui"
    addressed_prob: float = 1
    needs_screen_context: float = 0
    insert_into_active_app: float = 0
    cost: float = 0
    fallback_used: bool = False


def probability(answers, name):
    value = answers[name]["noul"]
    if type(value) not in (float, int) or not 0 <= value <= 1:
        raise ValueError(name)
    return value


class Decisions:
    def __init__(self, model=None, *, timeout=0.4, client=None):
        self.model = model or os.getenv("OPENDIVE_DECISION_MODEL") or DEFAULT_MODEL
        self.timeout = timeout
        self.client = client or httpx.AsyncClient(trust_env=False)

    async def close(self):
        await self.client.aclose()

    async def decide(self, key, state, *, gate, recorder, zdr=False):
        started = monotonic()
        text = state["utterance"].strip()
        stop = STOP.fullmatch(text)
        directed = not gate or bool(WAKE.match(text) or stop)
        fallback = "screen_gui" if directed else "ambient_rejected"
        if directed and state["active_hermes_jobs"]:
            if re.fullmatch(
                r"(?i)(?:stop|cancel) (?:that|(?:the )?(?:job|research|background task))[.!?]*",
                text,
            ):
                fallback = "cancel_active_job"
            elif re.match(
                r"(?i)^(?:focus only on|steer the job|update the research)\b", text
            ):
                fallback = "steer_active_job"
        result = Decision(fallback, float(directed), fallback_used=True)
        if key and not stop:
            try:
                async with asyncio.timeout(self.timeout):
                    body = {
                        "model": self.model,
                        "state": json.dumps(
                            state, ensure_ascii=False, separators=(",", ":")
                        ),
                        "questions": {
                            k: v
                            for k, v in QUESTIONS.items()
                            if gate or k != "addressed_to_assistant"
                        },
                    }
                    if zdr:
                        body["provider"] = {"zdr": True}
                    response = await self.client.post(
                        URL,
                        headers={"Authorization": "Bearer " + key},
                        json=body,
                        timeout=self.timeout,
                    )
                    response.raise_for_status()
                    data = response.json()
                    a = data["answers"]
                    p = probability(a, "addressed_to_assistant") if gate else 1
                    route = a["route"]["choice"]
                    if route not in QUESTIONS["route"]["criteria"]:
                        raise ValueError("route")
                    cost = (data.get("usage") or {}).get("cost") or 0
                    if (
                        type(cost) not in (float, int)
                        or not math.isfinite(cost)
                        or cost < 0
                    ):
                        raise ValueError("cost")
                    result = Decision(
                        "ambient_rejected" if p < 0.5 else route,
                        p,
                        probability(a, "needs_screen_context"),
                        probability(a, "insert_into_active_app"),
                        cost,
                    )
            except (
                httpx.HTTPError,
                OSError,
                ValueError,
                KeyError,
                TypeError,
                AttributeError,
                OverflowError,
            ):
                pass
        recorder.event(
            "decision.route",
            model=self.model,
            latency_ms=round((monotonic() - started) * 1000, 2),
            cost=result.cost,
            route=result.route,
            addressed_prob=result.addressed_prob,
            fallback_used=result.fallback_used,
        )
        return result
