"""Per-connection controller. The socket reader never waits for a model or desktop action."""

import asyncio
import json
import logging
import re
from collections import deque
from contextlib import aclosing
from time import monotonic
from uuid import uuid4

import httpx
from pydantic import ValidationError

from . import instant
from .batch import Dispatch
from .diagnostics import preview
from .harness import PROFILES, Call, Context, Router, calendar_grid
from .progress import MAX_ACTIONS, Progress, action_cost
from .protocol import (
    CAPABILITIES,
    MIC,
    SCREEN,
    Envelope,
    ReactiveClick,
    State,
    Telemetry,
    encode,
    screen_parts,
)
from .recorder import Recorder
from .safety import desktop_block
from .tools import (
    ACTIONS,
    KEY_ERROR,
    TOOLS,
    Inspect,
    Keys,
    annotation,
    public_speech,
    spoken_reply,
    validation_hint,
    viewport,
)
from .voice import Voice

LOG = logging.getLogger(__name__)
DESKTOP = frozenset(ACTIONS) | {"batch_actions", "reactive_click"}
REACTIVE_GRACE = 1.0
FRAME_TIMEOUT = 0.65


def uid():
    return str(uuid4())


class Halt(Exception):
    pass


class Reflex:
    """Only the matching terminal message arms the verification frame latch."""

    def __init__(self):
        loop = asyncio.get_running_loop()
        self.id = uid()
        self.ended = loop.create_future()
        self.frame = loop.create_future()
        self.actions = 0
        self.pending_meta = None
        self.cancelled = False


class Observation:
    """Latch one correlated frame even if the stream producer is still draining."""

    def __init__(self, batch_id, profile):
        self.batch_id = batch_id
        self.options = {
            "observation_id": uid(),
            "max_edge": profile.edge,
            "quality": profile.quality,
            "include_ax": True,
            "settle_ms_max": profile.settle_ms_max,
        }
        self.deadline = None
        self.pending_meta = None
        self.fallback = False
        self.ready = asyncio.Event()
        self.frame = None

    def accept(self, meta, raw):
        if (
            self.deadline is None
            or meta is self.pending_meta
            or self.frame
            or (meta.observation_id or "").lower() != self.options["observation_id"]
        ):
            return
        if meta.batch_id:
            if meta.batch_id.lower() != self.batch_id or meta.trigger != "post_action":
                return
        elif not self.fallback or meta.trigger not in ("post_action", "on_demand"):
            return
        self.frame = (meta, raw)
        self.ready.set()


class Session:
    def __init__(self, ws, cfg, router=None, voice=Voice):
        self.ws = ws
        self.cfg = cfg
        self.router = router or Router()
        self.recorder = Recorder(enabled=cfg.local_text_log)
        self.recorder.protect(cfg.openrouter_api_key)
        self.router.recorder = self.recorder
        self.voice = voice(self)
        self.lock = asyncio.Lock()
        self.state = State.IDLE
        self.task = None
        self.turn_id = None
        self.prompt = self.batch = None
        self.context = Context()
        self.annotations = {}
        self.frame = self.meta = self.image = None
        self.roi_wait = self.crop = None
        self.inspections = 0
        self.reflex = None
        self.reflex_used = False
        self.capabilities = frozenset()
        self.push = None
        self.fresh = asyncio.Event()
        self.awaiting_frame = False
        self.last_scroll = None
        self.seen_inputs = deque(maxlen=64)
        self.input_epoch = 0
        self.seen_frames = deque(maxlen=64)
        self.observed = None
        self.session_id = uid()
        self.unknown_cost = False
        self.usage_received = False
        self.closed = False
        self.action_count = 0
        self.action_issue = False
        self.progress = Progress()
        self.voice_command = None

    def safe(self, text):
        return preview(text, self.recorder.secrets)

    async def open(self):
        self.voice.warm()

    async def close(self):
        self.closed = True
        if self.task:
            self.task.cancel("connection_closed")
            await asyncio.gather(self.task, return_exceptions=True)
        try:
            await self.voice.close()
            await self.router.close()
        finally:
            self.recorder.event("connection.closed", state=self.state)
            await self.recorder.close()

    async def send(self, event, **payload):
        async with self.lock:
            if not self.closed:
                raw = encode(event, **payload)
                if event not in ("pong", "audio.level"):
                    self.recorder.submit("ipc.out", raw)
                await self.ws.send_text(raw)

    async def binary_out(self, raw, epoch):
        async with self.lock:
            if not self.closed and self.voice.can_play(epoch):
                await self.ws.send_bytes(raw)

    async def stop_playback(self, reason):
        self.voice.silence()
        await self.send("audio.stop_playback", reason=reason)

    async def reply(self, text):
        epoch = self.voice.tts_epoch
        await self.entry("assistant", text)
        if self.voice.can_play(epoch):
            self.voice.say(spoken_reply(text, self.context.goal), True)

    async def change(self, state, reason):
        if self.state == state:
            return
        previous, self.state = self.state, state
        self.recorder.event(
            "state.changed", state=state, previous=previous, reason=reason
        )
        await self.send("state.changed", state=state, previous=previous, reason=reason)

    async def entry(self, role, text, entry_id=None, **extra):
        key = entry_id or uid()
        await self.send(
            "transcript.delta" if entry_id else "transcript.append",
            role=role,
            text=text,
            entry_id=key,
            **extra,
        )
        return key

    async def clear(self, ids=None):
        if ids:
            for key in ids:
                self.annotations.pop(key, None)
        else:
            self.annotations.clear()
        await self.send("overlay.command", op="clear", ids=ids or [])

    async def interrupt(self, destination, reason):
        if reason != "new_input":
            self.input_epoch += 1
        self.voice.silence()
        task, self.task = self.task, None
        if task and not task.done():
            self.recorder.event(
                "turn.interrupt",
                destination=destination,
                reason=reason,
                state=self.state,
            )
            LOG.info(
                "turn.interrupt turn=%s reason=%r state=%s",
                self.turn_id,
                self.safe(reason),
                self.state,
            )
            task.cancel(self.safe(reason))
        if self.reflex:
            await self.cancel_reflex(
                self.reflex,
                "user_override"
                if reason in ("mouse_move", "mouse_click", "esc_esc", "stop_button")
                else "session_stop"
                if destination == State.IDLE
                else "barge_in"
                if reason in ("barge_in", "new_input")
                else "daemon_cancel",
            )
        batch = self.batch
        self.clear_turn()
        stop = destination == State.IDLE
        await self.send(
            "audio.stop_playback", reason="session_stop" if stop else "barge_in"
        )
        if batch:
            await self.send(
                "action.cancel_batch",
                batch_id=batch[0],
                reason="session_stop"
                if stop
                else "user_override"
                if destination == State.PAUSED_USER_TAKEOVER
                else "barge_in",
            )
        if task:
            await asyncio.gather(task, return_exceptions=True)
        if stop:
            await self.clear()
            self.frame = self.meta = self.image = None
            self.context = Context()
        await self.change(destination, reason)
        if stop:
            self.recorder.finish()

    async def barge(self):
        self.recorder.event("barge.in", state=self.state, ptt=self.cfg.ptt_active)
        LOG.info(
            "barge.in turn=%s state=%s ptt=%s",
            self.turn_id,
            self.state,
            self.cfg.ptt_active,
        )
        # A pause ends on an actual command, not just a VAD trigger.
        if self.state not in (State.IDLE, State.PAUSED_USER_TAKEOVER):
            await self.interrupt(State.LISTENING, "barge_in")
        else:
            self.recorder.event("barge.suppressed", reason=self.state)

    async def binary(self, channel, flags, seq, body):
        if self.state == State.IDLE:
            return
        if channel == MIC:
            self.voice.mic(body, bool(flags))
        elif channel == SCREEN:
            image = screen_parts(body)
            if not self.meta and image[0].lower() in self.seen_frames:
                return
            self.image = image
            self.pair()
        else:
            raise ValueError("wrong direction")

    def pair(self):
        if not self.meta or not self.image:
            return
        if self.meta.frame_id.lower() != self.image[0].lower():
            self.image = self.meta = None
            raise ValueError("mismatched frame")
        self.recorder.frame(self.meta, self.image[1])
        if self.cfg.display and self.cfg.display.id == self.meta.display_id:
            frame_id = self.meta.frame_id.lower()
            if frame_id in self.seen_frames:
                LOG.warning("frame.replayed id=%s", frame_id)
                self.meta = self.image = None
                return
            self.seen_frames.append(frame_id)
            run = self.reflex
            if (
                self.meta.trigger == "reactive_end"
                and not self.meta.roi
                and run
                and run.ended.done()
                and not run.ended.cancelled()
                and not run.cancelled
                and self.meta is not run.pending_meta
                and not run.frame.done()
            ):
                run.frame.set_result((self.meta, self.image[1]))
            if self.roi_wait and self.meta.trigger == "roi":
                request_id, basis, roi, future = self.roi_wait
                if (
                    not future.done()
                    and self.meta.roi == roi
                    and (self.meta.observation_id or "").lower() == request_id
                    and (self.meta.basis_frame_id or "").lower() == basis.lower()
                ):
                    future.set_result((self.meta, self.image[1]))
            if self.meta.roi or self.meta.trigger in ("roi", "reactive_end"):
                self.meta = self.image = None
                return
            if self.meta.observation_id or self.meta.batch_id:
                if self.push:
                    self.push.accept(self.meta, self.image[1])
                self.meta = self.image = None
                return
            self.frame = (self.meta, self.image[1])
            self.fresh.set()
        self.meta = self.image = None

    async def handle(self, event, p, *, raw=None):
        if event == "session.config_update":
            self.recorder.protect(p.openrouter_api_key)
            if "local_text_log" in p.model_fields_set:
                self.recorder.configure(p.local_text_log)
        if event != "session.start":
            self.recorder.inbound(event, p, raw)

        if event == "models.status_request":
            return await self.voice.status()
        if event == "models.download_request":
            self.voice.warm(True)
            return
        if event == "session.start":
            if self.state != State.IDLE:
                self.voice.reset()
                await self.interrupt(State.IDLE, "restart")
            self.last_scroll = None
            self.seen_inputs.clear()
            self.capabilities = frozenset(CAPABILITIES).intersection(p.capabilities)
            self.router.capabilities = self.capabilities
            self.cfg = self.cfg.model_copy(
                update={
                    k: v
                    for k, v in p
                    if k != "capabilities" and k in p.model_fields_set
                }
            )
            self.router.totals = Telemetry()
            if self.cfg.openrouter_api_key:
                self.router.warm()
            self.unknown_cost = False
            self.session_id = uid()
            self.recorder.start(self.session_id, self.cfg.local_text_log)
            self.recorder.inbound(event, p, raw)
            await self.change(State.LISTENING, "session_started")
            await self.voice.session_started()
            return
        if event == "session.config_update":
            old = self.cfg
            self.cfg = old.model_copy(
                update={k: getattr(p, k) for k in p.model_fields_set}
            )
            if old.tts_enabled and not self.cfg.tts_enabled:
                await self.stop_playback("tts_muted")
            elif self.cfg.tts_enabled and not old.tts_enabled:
                self.voice.resume_tts()
            display_changed = self.cfg.display != old.display
            if display_changed or old.mode != self.cfg.mode:
                self.last_scroll = None
            follow = (
                display_changed
                and self.cfg.display is not None
                and self.state in (State.THINKING, State.ACTING)
                and self.cfg == old.model_copy(update={"display": self.cfg.display})
            )
            if display_changed:
                if self.meta:
                    # Ignore the remaining binary half of an old-display frame.
                    self.seen_frames.append(self.meta.frame_id.lower())
                self.frame = self.image = self.meta = self.observed = None
                self.crop = None
                if self.push:
                    self.push.frame = None
                    self.push.ready.clear()
                self.fresh.clear()
            if self.state != State.IDLE and (
                old.mode != self.cfg.mode
                or (display_changed and (not follow or self.reflex is not None))
                or self.capped()
            ):
                await self.interrupt(
                    State.PAUSED_USER_TAKEOVER if self.capped() else State.LISTENING,
                    "configuration_changed",
                )
            # A dispatched action already schedules its own post-action capture.
            elif follow and not self.awaiting_frame and not self.action_count:
                await self.request_frame("observe")
            if self.cfg.mic_muted or old.ptt_enabled != self.cfg.ptt_enabled:
                self.voice.reset()
            if (
                self.cfg.ptt_enabled
                and self.state != State.IDLE
                and not self.cfg.mic_muted
            ):
                if self.cfg.ptt_active and not old.ptt_active:
                    await self.barge()
                if old.ptt_active and not self.cfg.ptt_active:
                    self.voice.enqueue((b"", True, True))
            return
        if event == "audio.interrupt":
            reason = {"tts_muted": "tts_muted", "user_barge_in": "barge_in"}.get(
                p.reason, "user_interrupt"
            )
            return await self.stop_playback(reason)
        if event in ("reactive.event", "reactive.ended"):
            run = self.reflex
            matched = bool(
                run
                and run.id == p.reactive_id.lower()
                and not run.ended.done()
                and not run.cancelled
            )
            self.recorder.event(event, matched=matched, **p.model_dump())
            if matched:
                run.actions = max(run.actions, p.actions)
                if event == "reactive.ended":
                    run.pending_meta = self.meta
                    run.ended.set_result(p)
                    LOG.info(
                        "reactive.ended reason=%s actions=%d p50_ms=%s p95_ms=%s cpm=%s",
                        p.reason,
                        p.actions,
                        p.reaction_p50_ms,
                        p.reaction_p95_ms,
                        p.clicks_per_min,
                    )
                    if p.reason in ("session_stop", "esc_esc", "user_override"):
                        await self.interrupt(
                            State.PAUSED_USER_TAKEOVER
                            if p.reason == "user_override"
                            else State.IDLE,
                            p.reason,
                        )
            return
        if event == "action.result":
            self.receive_result(p)
            return
        if self.state == State.IDLE:
            return
        match event:
            case "user.override" | "session.stop" | "session.pause":
                kill = event == "session.stop" or getattr(p, "kind", "") in (
                    "esc_esc",
                    "stop_button",
                )
                # Continued physical movement must not keep erasing a new
                # utterance or cancelling the in-flight transcription.
                if not kill and self.state == State.PAUSED_USER_TAKEOVER:
                    return
                self.voice.reset()
                await self.interrupt(
                    State.IDLE if kill else State.PAUSED_USER_TAKEOVER,
                    p.kind if event == "user.override" else p.reason,
                )
            case "session.resume":
                if self.state == State.PAUSED_USER_TAKEOVER and not self.capped():
                    await self.change(State.LISTENING, "resumed")
            case "perception.frame_meta":
                self.meta = p
                self.pair()
            case "user.confirmation_response":
                # v1 clients may still send a response from an old HUD.
                return
            case "user.text_input":
                if raw:
                    key = Envelope.model_validate_json(raw).id
                    if key in self.seen_inputs:
                        self.recorder.event("input.duplicate", source="ipc")
                        return
                    self.seen_inputs.append(key)
                self.voice.reset()
                await self.utterance(p.text)

    def receive_result(self, p):
        # Swift returns one terminal result per batch. Also accept older
        # per-action acknowledgments, but never attach a late result to a new batch.
        matched = False
        if self.batch:
            key, ids, done, future = self.batch
            action_id = p.action_id.lower()
            matched = (
                action_id in ids
                and (not p.batch_id or p.batch_id.lower() == key)
                and not future.done()
            )
            if matched:
                done.add(action_id)
                if (
                    p.status != "ok"
                    or p.error
                    or p.completed_count >= len(ids)
                    or done == ids
                ):
                    if self.push:
                        self.push.pending_meta = self.meta
                        self.push.deadline = (
                            monotonic()
                            + (self.push.options["settle_ms_max"] + 80) / 1000
                        )
                    future.set_result(p)
        self.recorder.event("action.result", matched=matched, **dict(p))
        error = self.safe(p.error) if p.error else None
        log = LOG.warning if not matched or p.status != "ok" or error else LOG.info
        log(
            "action.result turn=%s batch=%s action=%s status=%s completed=%d elapsed_ms=%d matched=%s error=%r",
            self.turn_id,
            p.batch_id,
            p.action_id,
            p.status,
            p.completed_count,
            p.elapsed_ms,
            matched,
            error,
        )

    def continuation(self, onset):
        if (
            self.voice_command
            and self.state == State.THINKING
            and not self.progress.dispatched
            and onset - self.voice_command[0] < 1.8
        ):
            return self.voice_command[1]
        return ""

    async def utterance(self, text, *, reported=False, hands_free=False):
        if self.state == State.IDLE or not text.strip():
            return
        self.input_epoch += 1
        epoch = self.input_epoch
        command = " ".join(text.casefold().strip(" .!,").replace(",", " ").split())
        if self.task and not self.task.done():
            await self.interrupt(State.LISTENING, "new_input")
        else:
            await self.stop_playback("barge_in")
        if epoch != self.input_epoch:
            return
        if not reported:
            await self.entry("user", text)
        if epoch != self.input_epoch or self.state == State.IDLE:
            return
        if self.capped():
            return await self.pause_cap()
        if match := re.fullmatch(
            r"(?:switch to |use )(fastest|normal)(?: mode)?", command
        ):
            self.cfg.speed = match[1]
            await self.entry("assistant", f"Using {match[1]} mode.")
            return
        local = (
            instant.parse(text, self.last_scroll)
            if self.cfg.mode == "act" and self.state != State.GUIDING
            else None
        )
        if not local and not self.cfg.openrouter_api_key:
            await self.entry("safety", "Set an OpenRouter API key to continue.")
            return
        self.turn_id = uid()
        self.recorder.turn_id = self.turn_id
        await self.change(State.THINKING, "user_input")
        await self.entry("tool", "Working…", tool_summary="Working…")
        # A voice command can race an override while the state event is sent.
        if (
            epoch == self.input_epoch
            and self.state == State.THINKING
            and self.task is None
        ):
            self.voice_command = (monotonic(), text) if hands_free else None
            self.progress = Progress()
            self.task = asyncio.create_task(self.run(text, local))

    def capped(self):
        cap = self.cfg.spend_cap_usd
        return cap is not None and (
            self.unknown_cost or self.router.totals.session_cost_usd >= cap
        )

    async def pause_cap(self):
        await self.change(State.PAUSED_USER_TAKEOVER, "spend_cap")
        await self.entry(
            "safety",
            "Cost unavailable. Session paused."
            if self.unknown_cost
            else "Spend cap reached. Raise the limit to continue.",
        )

    async def execute(self, steps, stop, *, capture=True):
        if blocked := desktop_block(self.cfg.mode, self.state):
            return blocked
        if self.action_count + len(steps) > PROFILES[self.cfg.speed].limit:
            return "Batch exceeds speed limit. Split into smaller batches."
        remaining = MAX_ACTIONS - self.progress.dispatched
        if action_cost(steps) > remaining:
            self.recorder.event(
                "action.blocked",
                reason="budget",
                remaining=remaining,
                requested=action_cost(steps),
            )
            return f"Batch exceeds the turn limit. Only {remaining} actions remain, including repeats."
        meta = self.frame[0] if self.frame else None
        app = meta.frontmost_app.name if meta else ""
        if error := self.progress.navigation(steps, app):
            self.recorder.event("action.blocked", reason="duplicate_url")
            self.action_issue = True
            await self.entry("tool", error, tool_summary="Duplicate navigation skipped")
            return error
        actions = []
        for tool, args in steps:
            if tool == "key_press" and (error := args.window_error(self.context.goal)):
                LOG.warning(
                    "action.blocked turn=%s reason=window_shortcut", self.turn_id
                )
                self.recorder.event(
                    "action.blocked",
                    reason="window_shortcut",
                    keys=args.keys,
                    error=error,
                )
                self.action_issue = True
                await self.entry("tool", error, tool_summary=error)
                return error
            if element_id := getattr(args, "element_id", None):
                current = (
                    next((e for e in meta.ax_elements if e.id == element_id), None)
                    if meta
                    else None
                )
                if not current:
                    return "Unknown element. Observe again."
                if self.observed and (
                    current not in self.observed.ax_elements
                    or meta.frontmost_app != self.observed.frontmost_app
                ):
                    LOG.warning(
                        "action.skipped turn=%s reason=changed_ax_target", self.turn_id
                    )
                    return "Changed AX target. Observe again."
            actions.append(
                {
                    "action_id": uid(),
                    "tool": tool,
                    "args": args.wire_args(),
                }
            )
        if self.capped():
            raise Halt("spend_cap")
        self.action_count += len(steps)
        self.progress.dispatch(steps)
        await self.change(State.ACTING, "dispatch")
        key = uid()
        future = asyncio.get_running_loop().create_future()
        self.push = (
            Observation(key, PROFILES[self.cfg.speed])
            if capture and "post_action_push" in self.capabilities
            else None
        )
        self.batch = (key, {a["action_id"] for a in actions}, set(), future)
        self.recorder.event(
            "action.execute",
            batch_id=key,
            actions=actions,
            speed=self.cfg.speed,
            stop_on_ui_change=stop,
            dispatched=self.progress.dispatched,
            remaining=MAX_ACTIONS - self.progress.dispatched,
        )
        LOG.info(
            "action.execute turn=%s batch=%s speed=%s stop_on_ui_change=%s dispatched=%d actions=%s",
            self.turn_id,
            key,
            self.cfg.speed,
            stop,
            self.progress.dispatched,
            [(a["action_id"], a["tool"]) for a in actions],
        )
        try:
            await self.send(
                "action.execute",
                batch_id=key,
                speed=self.cfg.speed,
                stop_on_ui_change=stop,
                actions=actions,
                **({"capture_after": self.push.options} if self.push else {}),
            )
            result = await asyncio.wait_for(future, 60)
        except TimeoutError:
            self.recorder.event("action.timeout", batch_id=key)
            LOG.warning("action.timeout turn=%s batch=%s", self.turn_id, key)
            await self.send("action.cancel_batch", batch_id=key, reason="barge_in")
            await self.entry(
                "tool", "Desktop action timed out. Its outcome is unknown."
            )
            raise Halt("action_timeout") from None
        finally:
            self.batch = None
        self.progress.acknowledge(steps, result, app)
        if result.status != "ok" or result.error:
            name = next(
                a["tool"] for a in actions if a["action_id"] == result.action_id.lower()
            )
            detail = f"{name} ({result.status})"
            if result.error:
                detail += f": {result.error}"
            await self.entry("tool", detail, tool_summary=detail)
        if result.status in ("aborted", "blocked_guide_mode"):
            # A human takeover or Guide lock must never trigger autonomous retries.
            raise Halt("action_" + result.status)
        if self.progress.off_target_limit:
            raise Halt("off_target_limit")
        self.action_issue = bool(result.status == "error" or result.error)
        await self.change(
            State.THINKING, "action_recovery" if self.action_issue else "batch_complete"
        )
        return result.model_dump_json()

    async def cancel_reflex(self, run, reason):
        if run.cancelled or (run.ended.done() and not run.ended.cancelled()):
            return
        run.cancelled = True
        self.recorder.event(
            "reactive.cancel", reactive_id=run.id, reason=reason, actions=run.actions
        )
        await self.send("reactive.cancel", reactive_id=run.id, reason=reason)
        run.ended.cancel()

    async def reactive_click(self, args):
        if blocked := desktop_block(self.cfg.mode, self.state):
            return blocked
        if self.capped():
            raise Halt("spend_cap")
        basis = self.observed
        if (
            not basis
            or basis.roi
            or not self.cfg.display
            or basis.display_id != self.cfg.display.id
            or not self.frame
            or self.frame[0].frontmost_app != basis.frontmost_app
        ):
            return "Need a current full frame in the same window."
        if (
            self.reflex_used
            or self.action_count
            or self.progress.dispatched >= MAX_ACTIONS
        ):
            return "Run at most one reactive loop per command, alone in its response."
        if args.action.keys:
            try:
                chord = Keys(keys=args.action.keys, reason="reactive")
            except ValidationError:
                return KEY_ERROR
            if error := chord.window_error(self.context.goal):
                self.recorder.event(
                    "action.blocked",
                    reason="window_shortcut",
                    keys=chord.keys,
                    error=error,
                )
                return error
            args.action.keys = chord.keys

        def intersects(a, b):
            return all(a[i] < b[i + 2] and b[i] < a[i + 2] for i in (0, 1))

        for meta in (basis, self.frame[0]):
            masked = [r.bounds for r in meta.redacted_regions] + [
                e.bounds for e in meta.ax_elements if e.secure
            ]
            if any(
                intersects(region, box)
                for box in masked
                for region in (args.roi, args.signature.template_roi)
                if region
            ):
                return "Reactive region intersects redacted or secure content."
        run = self.reflex = Reflex()
        self.reflex_used = True
        self.action_count += 1
        self.progress.dispatched += 1
        opts = args.model_dump(exclude_none=True)
        opts.update(
            reactive_id=run.id,
            basis_frame_id=basis.frame_id,
            display_id=basis.display_id,
        )
        opts["action"] = args.action.model_dump()
        try:
            await self.change(State.ACTING, "reactive_start")
            self.recorder.event("reactive.start", **opts)
            await self.send("reactive.start", **opts)
            try:
                async with asyncio.timeout(args.timeout_ms / 1000 + REACTIVE_GRACE):
                    result = await asyncio.shield(run.ended)
            except TimeoutError:
                await self.cancel_reflex(run, "daemon_cancel")
                await self.entry(
                    "tool", "Reactive loop timed out. Its final state is unknown."
                )
                raise Halt("reactive_timeout") from None
            if result.reason in ("session_stop", "user_override", "esc_esc"):
                raise Halt(result.reason)
            self.progress.completed[args.action.tool] += result.actions
            # Don't execute trailing parallel calls on stale coordinates.
            self.action_issue = True
            await self.change(State.THINKING, "reactive_ended")
            try:
                await asyncio.wait_for(asyncio.shield(run.frame), FRAME_TIMEOUT)
            except TimeoutError:
                self.recorder.event(
                    "frame.timeout", reason="reactive_end", reactive_id=run.id
                )
                await self.entry(
                    "tool",
                    "No reactive verification frame arrived. Stopped without retrying.",
                )
                raise Halt("missing_reactive_frame") from None
            if result.error:
                await self.entry("tool", result.error, tool_summary="reactive_click")
            return result.model_dump_json(exclude={"reactive_id"}, exclude_none=True)
        finally:
            if not self.closed:
                await self.cancel_reflex(run, "daemon_cancel")

    async def inspect(self, args):
        if (
            not self.observed
            or self.action_count
            or self.observed.roi
            or self.inspections >= 3
        ):
            return "Inspect only a fresh full frame before acting, up to three times."
        self.inspections += 1
        basis = self.observed.frame_id
        roi = [args.x1, args.y1, args.x2, args.y2]
        key = uid()
        future = asyncio.get_running_loop().create_future()
        self.roi_wait = (key, basis, roi, future)
        try:
            opts = {
                "reason": "roi",
                "request_id": key,
                "basis_frame_id": basis,
                "roi": roi,
                "include_ax": False,
                "max_edge": 1024,
                "quality": 75,
            }
            self.recorder.event("frame.request", **opts)
            await self.send("perception.request_frame", **opts)
            crop = await asyncio.wait_for(future, FRAME_TIMEOUT)
            if self.roi_wait and self.observed and self.observed.frame_id == basis:
                self.crop = crop
                self.recorder.event(
                    "frame.received",
                    reason="roi",
                    frame_id=crop[0].frame_id,
                    timing=crop[0].timing,
                )
                return "Inspect this crop. Use local normalized 0..1000 coordinates."
            return "Display changed. Replan."
        except TimeoutError:
            self.recorder.event("frame.timeout", reason="roi")
            return "Crop unavailable. Use full frame."
        finally:
            if self.roi_wait and self.roi_wait[0] == key:
                self.roi_wait = None

    async def tool(self, name, raw):
        model = TOOLS.get(name)
        if name == "reactive_click" and "reactive_reflex" in self.capabilities:
            model = ReactiveClick
        if name == "inspect_region" and "roi_capture" in self.capabilities:
            model = Inspect
        if not model:
            LOG.warning("tool.unknown turn=%s name=%r", self.turn_id, self.safe(name))
            return "Unknown tool"
        try:
            args = model.model_validate_json(raw)
            if self.observed and self.observed.roi and name != "reactive_click":
                args = viewport(args, self.observed.roi)
        except ValidationError as exc:
            LOG.warning("tool.invalid_arguments turn=%s name=%s", self.turn_id, name)
            if name == "key_press" or (
                name == "batch_actions"
                and any(
                    KEY_ERROR in e["msg"]
                    or ("keys" in e["loc"] and e["type"] != "missing")
                    for e in exc.errors(include_input=False)
                )
            ):
                self.recorder.event(
                    "tool.invalid_arguments", name=name, error=KEY_ERROR, arguments=raw
                )
                return KEY_ERROR
            error = validation_hint(exc)
            self.recorder.event(
                "tool.invalid_arguments", name=name, arguments=raw, error=error
            )
            return error
        await self.entry("tool", name, tool_summary=name)
        if name == "reactive_click":
            return await self.reactive_click(args)
        if name == "inspect_region":
            return await self.inspect(args)
        if name in ACTIONS:
            return await self.execute([(name, args)], True)
        if name == "batch_actions":
            return await self.execute(
                [(a.tool, a.args) for a in args.actions],
                args.stop_on_ui_change,
            )
        if self.cfg.mode == "guide":
            await self.change(State.GUIDING, "guide")
        if name.startswith("annotate_"):
            try:
                data = annotation(args, self.frame[0] if self.frame else None)
            except ValueError:
                return "Unknown element"
            key = args.id or uid()
            kind = name.removeprefix("annotate_")
            self.annotations[key] = (
                data.get("label") or data.get("title") or data.get("text") or kind,
                monotonic() + args.ttl_ms / 1000,
            )
            await self.send(
                "overlay.command",
                op="add",
                ids=[],
                annotation={
                    "id": key,
                    "kind": kind,
                    "ttl_ms": args.ttl_ms,
                    "data": data,
                },
            )
            return key
        if name == "clear_annotations":
            await self.clear(args.ids)
        if name in ("speak", "task_complete"):
            text = public_speech(args.text if name == "speak" else args.summary)
            if not text:
                LOG.warning("speech.suppressed turn=%s reason=non_public", self.turn_id)
                return "Use a brief direct reply to the user. No internal narration."
            if name == "task_complete" and not args.keep_annotations:
                await self.clear()
            if getattr(args, "priority", None) == "urgent":
                await self.stop_playback("barge_in")
            LOG.info("speech.public turn=%s text=%r", self.turn_id, self.safe(text))
            await self.reply(text)
        return "ok"

    async def request_frame(self, reason, **extra):
        profile = PROFILES[self.cfg.speed]
        self.recorder.event(
            "frame.request",
            reason=reason,
            max_edge=profile.edge,
            quality=profile.quality,
            **extra,
        )
        await self.send(
            "perception.request_frame",
            reason=reason,
            max_edge=profile.edge,
            quality=profile.quality,
            **extra,
        )

    async def pushed_frame(self, push):
        started = monotonic()
        try:
            if push.frame is None:
                try:
                    async with asyncio.timeout_at(push.deadline):
                        await push.ready.wait()
                except TimeoutError:
                    self.recorder.event(
                        "frame.timeout",
                        reason="post_action_push",
                        batch_id=push.batch_id,
                    )
            if push.frame is None:
                push.fallback = True
                await self.request_frame(
                    "post_action",
                    request_id=push.options["observation_id"],
                    include_ax=True,
                )
                try:
                    async with asyncio.timeout(FRAME_TIMEOUT):
                        await push.ready.wait()
                except TimeoutError:
                    self.recorder.event(
                        "frame.timeout",
                        reason="post_action_fallback",
                        batch_id=push.batch_id,
                    )
            self.frame = push.frame
            if self.frame:
                meta = self.frame[0]
                self.recorder.event(
                    "frame.received",
                    reason="post_action",
                    fallback=push.fallback,
                    batch_id=push.batch_id,
                    frame_id=meta.frame_id,
                    observation_id=meta.observation_id,
                    settle_ms=meta.settle_ms,
                    settled=meta.settled,
                    timing=meta.timing,
                    elapsed_ms=(monotonic() - started) * 1000,
                )
            return self.frame
        finally:
            if self.push is push:
                self.push = None

    async def capture(self, reason):
        if reason == "post_action" and self.reflex:
            run, self.reflex = self.reflex, None
            self.frame = run.frame.result()
            meta = self.frame[0]
            self.recorder.event(
                "frame.received",
                reason="reactive_end",
                reactive_id=run.id,
                frame_id=meta.frame_id,
                timing=meta.timing,
            )
            return self.frame
        if reason == "post_action" and self.push:
            return await self.pushed_frame(self.push)
        if reason == "post_action":
            await asyncio.sleep(PROFILES[self.cfg.speed].settle)
        started = monotonic()
        # Metadata already received before this request cannot prove a
        # post-action observation, even if its bytes arrive afterwards.
        pending_id = self.meta.frame_id.lower() if self.meta else None
        for attempt in range(2 if reason == "post_action" else 1):
            self.fresh.clear()
            LOG.info(
                "frame.request turn=%s reason=%s attempt=%d",
                self.turn_id,
                reason,
                attempt + 1,
            )
            self.awaiting_frame = True
            try:
                await self.request_frame(reason)
                async with asyncio.timeout(FRAME_TIMEOUT):
                    while True:
                        await self.fresh.wait()
                        self.fresh.clear()
                        if self.frame and (
                            reason != "post_action"
                            or (
                                self.frame[0].frame_id.lower() != pending_id
                                and self.frame[0].trigger != "diff"
                            )
                        ):
                            LOG.info(
                                "frame.received turn=%s reason=%s id=%s display=%s size=%dx%d bytes=%d ax=%d elapsed_ms=%d",
                                self.turn_id,
                                reason,
                                self.frame[0].frame_id,
                                self.frame[0].display_id,
                                self.frame[0].width,
                                self.frame[0].height,
                                len(self.frame[1]),
                                len(self.frame[0].ax_elements),
                                int((monotonic() - started) * 1000),
                            )
                            self.recorder.event(
                                "frame.received",
                                reason=reason,
                                frame_id=self.frame[0].frame_id,
                                display_id=self.frame[0].display_id,
                                timing=self.frame[0].timing,
                                settle_ms=self.frame[0].settle_ms,
                                elapsed_ms=int((monotonic() - started) * 1000),
                            )
                            return self.frame
            except TimeoutError:
                self.recorder.event("frame.timeout", reason=reason, attempt=attempt + 1)
                LOG.warning(
                    "frame.timeout turn=%s reason=%s attempt=%d",
                    self.turn_id,
                    reason,
                    attempt + 1,
                )
            finally:
                self.awaiting_frame = False
        if reason == "post_action":
            self.frame = None
        return self.frame

    async def events(self, messages):
        """Keep reading SSE while waiting for action results, with bounded backpressure."""
        pending = asyncio.Queue(maxsize=128)
        self.usage_received = False

        async def read():
            options = (
                {"minimal": True}
                if calendar_grid(self.cfg, self.context.goal, self.observed)
                else {}
            )
            async with aclosing(
                self.router.stream(self.cfg, messages, **options)
            ) as stream:
                async for kind, value in stream:
                    if kind == "usage":
                        self.usage_received = True
                        await self.entry("assistant", "", telemetry=value)
                    elif kind == "unknown_cost":
                        self.unknown_cost = True
                    else:
                        if kind == "tool":
                            self.recorder.event(
                                "model.tool",
                                id=value.id,
                                name=value.name,
                                arguments=value.arguments,
                            )
                            LOG.info(
                                "model.tool turn=%s id=%r name=%r",
                                self.turn_id,
                                self.safe(value.id),
                                self.safe(value.name),
                            )
                        await pending.put((kind, value))
                        # A completed tool can run before the next network read.
                        if kind in ("tool", "batch_item"):
                            await asyncio.sleep(0)

        async def produce():
            try:
                await read()
            finally:
                if not asyncio.current_task().cancelling():
                    await pending.put(None)

        reader = asyncio.create_task(produce())
        try:
            while item := await pending.get():
                yield item
            await reader
        finally:
            reader.cancel()
            await asyncio.gather(reader, return_exceptions=True)

    async def run_instant(self, text, command):
        self.context.goal = text
        self.recorder.event(
            "instant.hit", tool=command.tool, args=command.args.wire_args()
        )
        result = await self.execute([(command.tool, command.args)], True, capture=False)
        if not self.action_count:
            return "instant_blocked"
        outcome = json.loads(result)
        if (
            outcome["status"] != "ok"
            or outcome.get("error")
            or not outcome["completed_count"]
        ):
            await self.reply("That command failed.")
            return "instant_failed"
        if command.tool == "scroll":
            self.last_scroll = (monotonic(), command)
        await self.reply(command.ack)
        return "instant_complete"

    async def run(self, text, local=None):
        started = monotonic()
        turn_id = self.turn_id
        progress = self.progress
        reason = "unexpected_error"
        self.recorder.event(
            "turn.start",
            text=text,
            mode=self.cfg.mode,
            speed=self.cfg.speed,
            budget=MAX_ACTIONS,
        )
        LOG.info(
            "turn.start turn=%s mode=%s speed=%s",
            turn_id,
            self.cfg.mode,
            self.cfg.speed,
        )
        try:
            reason = (
                await self.run_instant(text, local)
                if local
                else await self.run_turn(text)
            )
        except asyncio.CancelledError as exc:
            reason = f"cancelled {exc.args[0] if exc.args else 'interrupted'}"
            raise
        except Halt as exc:
            reason = str(exc)
            if reason == "off_target_limit":
                self.recorder.event("turn.off_target_limit", misses=progress.misses)
                await self.reply(
                    "I couldn’t locate the control, so I stopped clicking."
                )
            if self.capped():
                reason = "spend_cap"
                await self.pause_cap()
        except (httpx.HTTPError, ValueError, KeyError, TypeError, RuntimeError) as exc:
            reason = f"request_failed {type(exc).__name__}"
            LOG.warning("turn.failure turn=%s type=%s", turn_id, type(exc).__name__)
            await self.entry(
                "safety", "Request failed. Check model, credentials and connection."
            )
        finally:
            self.recorder.event(
                "turn.end",
                reason=reason,
                state=self.state,
                elapsed_ms=int((monotonic() - started) * 1000),
                dispatched=progress.dispatched,
                completed=dict(progress.completed),
            )
            LOG.info(
                "turn.end turn=%s reason=%r state=%s elapsed_ms=%d",
                turn_id,
                self.safe(reason),
                self.state,
                int((monotonic() - started) * 1000),
            )
            # interrupt() detaches the task before cancellation and owns the
            # destination state. A stale turn must never resume a paused one.
            if self.task is asyncio.current_task():
                self.task = None
                self.clear_turn()
                if not self.closed and self.state not in (
                    State.IDLE,
                    State.PAUSED_USER_TAKEOVER,
                ):
                    await self.change(State.LISTENING, reason)

    def clear_turn(self):
        self.reflex = None
        self.reflex_used = False
        self.roi_wait = self.crop = None
        self.inspections = 0
        self.push = None
        self.prompt = self.batch = None
        self.action_count = 0
        self.action_issue = False
        self.observed = None
        self.voice_command = None
        self.progress = Progress()
        self.voice.turn_finished()

    async def run_turn(self, text):
        reason = "turn_start"
        delta = ""
        empty_retries = 0
        previous = None
        rejected = 0
        while True:
            await self.change(State.THINKING, "observe")
            if reason == "post_action":
                await self.entry(
                    "tool", "Checking the result…", tool_summary="Checking the result…"
                )
            if self.crop and reason == "observe":
                frame, self.crop = self.crop, None
            else:
                frame = await self.capture(reason)
            hint = self.progress.observe(previous, frame) if delta else ""
            if self.progress.off_target_limit:
                raise Halt("off_target_limit")
            if self.progress.dispatched >= MAX_ACTIONS:
                self.recorder.event("action.limit", dispatched=self.progress.dispatched)
                summary = self.progress.summary(frame)
                await self.reply(summary)
                return "action_limit"
            self.observed = frame[0] if frame else None
            missing = reason == "post_action" and frame is None
            if hint:
                self.recorder.event(
                    "turn.recovery",
                    hint=hint,
                    repeats=self.progress.repeats,
                    focus_lost=self.progress.focus_lost,
                    misses=self.progress.misses,
                )
                LOG.info(
                    "turn.recovery turn=%s repeats=%d focus_lost=%s",
                    self.turn_id,
                    self.progress.repeats,
                    self.progress.focus_lost,
                )
            if delta:
                hint += " " + self.progress.delta(previous, frame)
            if frame and frame[0].roi and previous:
                # A crop usually omits both title and AX. Keep the parent window
                # identity as data, never reuse full-frame element coordinates.
                hint += f" Crop of {previous[0].frontmost_app.window_title[:100]!r}."
            if self.progress.submitted:
                hint += " URL already submitted. For a show request finish once visible. Don't renavigate."
            if self.inspections >= 3:
                hint += " Zoom exhausted. Use visible evidence or report the blocker."
            remaining = MAX_ACTIONS - self.progress.dispatched
            if remaining <= 5:
                hint += f" Only {remaining} desktop actions remain. Verify progress and avoid retries."
            await self.context.add(text, frame, delta, hint)
            previous = frame
            text = ""
            self.annotations = {
                k: v for k, v in self.annotations.items() if v[1] > monotonic()
            }
            messages = self.context.messages(
                self.cfg, {k: v[0] for k, v in self.annotations.items()}
            )
            self.action_count = 0
            self.action_issue = False
            calls, finished = await self.model_response(messages, missing)
            if self.capped():
                await self.pause_cap()
                return "spend_cap"
            if self.action_count:
                rejected = 0
                delta = ", ".join(c.name for c in calls if c.name in DESKTOP)
                reason = "post_action"
                continue
            if missing:
                await self.entry(
                    "tool",
                    "Could not verify the action. No fresh screen frame arrived.",
                )
                return "missing_post_action_frame"
            if finished:
                return finished
            if any(c.name in DESKTOP for c in calls) or (
                not self.crop and any(c.name == "inspect_region" for c in calls)
            ):
                rejected += 1
                if rejected >= 3:
                    await self.entry(
                        "tool",
                        "Stopped after three rejected desktop requests. No further input was sent.",
                    )
                    return "repeated_rejection"
            if not calls or all(c.name in ("speak", "task_complete") for c in calls):
                if not empty_retries:
                    empty_retries += 1
                    self.context.turns[-1].history.append(
                        {
                            "role": "user",
                            "content": "Return only tool calls. Use speak for a direct answer or a question.",
                        }
                    )
                    reason = "observe"
                    delta = ""
                    continue
                await self.entry(
                    "tool", "No usable response from the model. Please try again."
                )
                return "no_public_response"
            reason = "observe"
            delta = ""

    async def batch_item(self, part, display, missing):
        if self.capped():
            raise Halt("spend_cap")
        if display != self.cfg.display or missing or self.crop or self.action_issue:
            return "Batch stopped. Replan from fresh evidence."
        # Use the normal batch validator and dispatch path for each item,
        # including crop mapping, budget, live mode and shortcut checks.
        raw = json.dumps({"actions": [part.action], "stop_on_ui_change": part.stop})
        return await self.tool("batch_actions", raw)

    async def model_response(self, messages, missing):
        """Dispatch actions as they stream. Completion needs the entire response."""
        display = self.cfg.display
        history = self.context.turns[-1].history
        calls = []
        results = []
        streamed = None
        try:
            async with aclosing(self.events(messages)) as events:
                async for kind, value in events:
                    if kind == "batch_item":
                        if any(c.id == value.id for c in calls):
                            continue
                        if streamed is None:
                            streamed = Dispatch(value.id)
                        if streamed.id != value.id:
                            raise ValueError("Interleaved batches")
                        streamed.actions.append(value.action)
                        self.recorder.event(
                            "batch.item",
                            call_id=value.id,
                            index=len(streamed.actions) - 1,
                            action=value.action,
                        )
                        result = await self.batch_item(value, display, missing)
                        streamed.record(result)
                        if streamed.error:
                            # Closing the producer drops even already queued suffixes.
                            break
                    elif kind == "tool":
                        if any(c.id == value.id for c in calls):
                            LOG.warning(
                                "tool.duplicate turn=%s id=%r",
                                self.turn_id,
                                self.safe(value.id),
                            )
                            continue
                        if self.capped():
                            raise Halt("spend_cap")
                        if streamed and (
                            value.name != "batch_actions" or value.id != streamed.id
                        ):
                            raise ValueError("Wrong streaming batch")
                        calls.append(value)
                        if streamed is not None:
                            result = streamed.summary()
                            streamed = None
                        elif display != self.cfg.display:
                            result = "Display changed. Replan on the new screen."
                        elif self.crop:
                            result = "Deferred until crop inspection."
                        elif missing and value.name in DESKTOP:
                            result = "No fresh frame. Cannot safely replay the action."
                        elif value.name in ("task_complete", "speak"):
                            # A later delta may still contain an action, even
                            # when task_complete was the first call to parse.
                            result = (
                                "Deferred until the post-action frame has been checked."
                            )
                        elif self.action_issue and value.name in DESKTOP:
                            result = "Skipped after the preceding action stopped. Inspect the new frame and replan."
                            LOG.info(
                                "tool.skipped turn=%s name=%s reason=action_issue",
                                self.turn_id,
                                value.name,
                            )
                        else:
                            result = await self.tool(value.name, value.arguments)
                        results.append(
                            {
                                "role": "tool",
                                "tool_call_id": value.id,
                                "content": result,
                            }
                        )
        except (httpx.HTTPError, ValueError, TypeError, KeyError) as exc:
            # A malformed trailing delta or dropped SSE connection must not
            # erase a completed action or cause it to be blindly replayed.
            if not streamed and (not self.action_count or len(results) != len(calls)):
                raise
            LOG.warning(
                "stream.interrupted_after_action turn=%s type=%s",
                self.turn_id,
                type(exc).__name__,
            )
            if self.cfg.spend_cap_usd is not None and not self.usage_received:
                self.unknown_cost = True

        if streamed is not None:
            # A truncated/refused call still needs a valid assistant/tool pair.
            # Include only the attempted prefix and never replay the tail.
            streamed.error = (
                streamed.error or "Batch stream interrupted. Verify completed actions."
            )
            if self.cfg.spend_cap_usd is not None and not self.usage_received:
                self.unknown_cost = True
            self.action_issue = True
            self.recorder.event(
                "batch.stopped", call_id=streamed.id, error=streamed.error
            )
            calls.append(
                Call(
                    streamed.id,
                    "batch_actions",
                    json.dumps({"actions": streamed.actions}),
                    True,
                )
            )
            results.append(
                {
                    "role": "tool",
                    "tool_call_id": streamed.id,
                    "content": streamed.summary(),
                }
            )
        desktop = any(c.name in DESKTOP for c in calls)
        finished = None
        if (
            not desktop
            and not any(c.name == "inspect_region" for c in calls)
            and not missing
            and not self.capped()
            and display == self.cfg.display
        ):
            # Pick at most one public utterance, preferring verified completion
            # regardless of the order in which parallel deltas arrived.
            ordered = sorted(
                zip(calls, results, strict=True),
                key=lambda item: item[0].name != "task_complete",
            )
            for call, result in ordered:
                if call.name not in ("speak", "task_complete"):
                    continue
                if finished:
                    result["content"] = "Skipped redundant speech."
                    continue
                result["content"] = await self.tool(call.name, call.arguments)
                if result["content"] == "ok":
                    finished = (
                        "task_complete"
                        if call.name == "task_complete"
                        else "speech_finished"
                    )
        elif any(c.name in ("task_complete", "speak") for c in calls):
            LOG.info(
                "task_complete.deferred turn=%s desktop=%s missing_frame=%s",
                self.turn_id,
                desktop,
                missing,
            )
        if calls:
            self.recorder.event("tool.results", results=results)
            history.extend(
                [
                    {
                        "role": "assistant",
                        "content": None,
                        "tool_calls": [c.wire() for c in calls],
                    },
                    *results,
                ]
            )
        return calls, finished
