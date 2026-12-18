"""User-private, bounded NDJSON broker. Only Session may perform desktop I/O."""

import asyncio
import base64
import json
import os
import socket
import stat
from pathlib import Path
from typing import Literal
from uuid import uuid4

from pydantic import Field

from .hermes_client import sanitized, snapshot
from .protocol import Empty, Name, Schema, State
from .tools import ReadText


class Meta(Schema):
    source: Literal["hermes_cli", "hermes_webui", "hermes_cron", "mcp"] = "mcp"
    origin_chain: list[str] = Field(default_factory=list)
    hop_count: int = Field(default=0, ge=0)


class Request(Schema):
    id: Name
    method: Name
    params: dict
    meta: Meta


class Observe(Schema):
    include_screenshot: bool = False
    include_ocr: bool = False


class Goal(Schema):
    goal: Name
    timeout_s: int = Field(default=120, ge=1, le=600)


class Annotate(Schema):
    goal: Name
    instruction: str = ""


class Cancel(Schema):
    reason: str = "mcp_cancel"


PARAMS = {
    "desktop_status": Empty,
    "desktop_cancel": Cancel,
    "desktop_annotate": Annotate,
    "desktop_run_goal": Goal,
    "desktop_observe": Observe,
}


class Refusal(Exception):
    pass


class MCPBroker:
    def __init__(self, session, path=None):
        self.session = session
        self.path = Path(
            path
            or os.getenv("OPENDIVE_MCP_SOCKET")
            or "~/Library/Application Support/OpenDive/mcp-broker.sock"
        ).expanduser()
        self.server = None
        self.clients = set()
        self.identity = None

    @property
    def active(self):
        return self.server is not None and self.server.is_serving()

    async def start(self):
        if self.active:
            return
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        folder = self.path.parent.lstat()
        if (
            folder.st_uid != os.getuid()
            or not stat.S_ISDIR(folder.st_mode)
            or folder.st_mode & 0o022
        ):
            raise PermissionError("Unsafe socket directory")
        # Bind explicitly. asyncio's path= variant can unlink a live socket.
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            try:
                old = self.path.lstat()
            except FileNotFoundError:
                pass
            else:
                if not stat.S_ISSOCK(old.st_mode) or old.st_uid != os.getuid():
                    raise PermissionError("Unsafe broker path")
                try:
                    async with asyncio.timeout(0.25):
                        _, peer = await asyncio.open_unix_connection(self.path)
                except ConnectionRefusedError:
                    if self.path.lstat().st_ino == old.st_ino:
                        self.path.unlink()
                else:
                    peer.close()
                    raise FileExistsError("Broker already running")
            sock.bind(str(self.path))
            self.identity = self.path.lstat().st_ino
            self.path.chmod(0o600)
            self.server = await asyncio.start_unix_server(
                self.serve, sock=sock, limit=65536
            )
        except BaseException:
            sock.close()
            self.unlink()
            raise

    def unlink(self):
        if self.identity is not None:
            try:
                info = self.path.lstat()
                if info.st_ino == self.identity and stat.S_ISSOCK(info.st_mode):
                    self.path.unlink()
            except FileNotFoundError:
                pass
            self.identity = None

    async def close(self):
        if self.server:
            self.server.close()
            await self.server.wait_closed()
            self.server = None
        clients = list(self.clients)
        for task in clients:
            task.cancel()
        await asyncio.gather(*clients, return_exceptions=True)
        self.unlink()

    async def serve(self, reader, writer):
        task = asyncio.current_task()
        self.clients.add(task)
        try:
            while line := await asyncio.wait_for(reader.readline(), 30):
                try:
                    data = json.loads(line.decode("utf-8"))
                except ValueError:
                    data = None
                response = await self.handle(data)
                writer.write(json.dumps(response, ensure_ascii=False).encode() + b"\n")
                await asyncio.wait_for(writer.drain(), 5)
        except (ValueError, OSError):
            pass
        finally:
            self.clients.discard(task)
            writer.close()

    async def handle(self, data):
        key = (
            data.get("id")
            if isinstance(data, dict) and isinstance(data.get("id"), str)
            else ""
        )
        try:
            req = Request.model_validate(data)
            if req.meta.hop_count >= 1 or any(
                item.casefold().strip() == "opendive" for item in req.meta.origin_chain
            ):
                raise Refusal(
                    "loop_guard_exceeded", "A delegated run cannot return to OpenDive."
                )
            params = PARAMS[req.method].model_validate(req.params)
            if isinstance(params, (Goal, Annotate)) and not params.goal.strip():
                raise ValueError
            result = await self.dispatch(req, params)
            return {"id": key, "ok": True, "result": result, "error": None}
        except Refusal as exc:
            code, message = exc.args
        except TimeoutError:
            code, message = "timeout", "The desktop request timed out."
        except (ValueError, KeyError, TypeError):
            code, message = "invalid_params", "Invalid desktop request."
        except (OSError, RuntimeError):
            code, message = "app_disconnected", "OpenDive is disconnected."
        return {
            "id": key,
            "ok": False,
            "result": None,
            "error": {"code": code, "message": message},
        }

    async def dispatch(self, req, params):
        s = self.session
        connected = s is not None and not s.closed and "mcp_broker" in s.capabilities
        if req.method == "desktop_status":
            return {
                "connected": connected,
                "state": s.state if connected else State.IDLE,
                "mode": s.plan_cfg.mode if connected else None,
                "input_lease_owner": s.input_lease_owner if connected else None,
                "active_job_count": len(s.jobs.active) if connected and s.jobs else 0,
                "lockout_active": connected and s.locked_out,
            }
        if not connected:
            raise Refusal("app_disconnected", "Connect OpenDive first.")
        if s.jobs and s.jobs.waiting:
            raise Refusal(
                "loop_guard_exceeded", "A foreground turn is waiting for Hermes."
            )
        if isinstance(params, Cancel):
            active = bool(s.mcp_request)
            if active:
                await s.interrupt(State.LISTENING, "mcp_cancel")
            return {"cancelled": active}
        if s.locked_out or s.unavailable:
            raise Refusal("lockout_active", "Desktop control is temporarily locked.")
        if (
            s.input_lease_owner
            or s.mcp_request
            or s.routing
            or s.awaiting_frame
            or s.observing
        ):
            raise Refusal("lease_busy", "Desktop in use.")
        if isinstance(params, Observe):
            s.observing = True
            epoch = s.input_epoch
            try:
                async with asyncio.timeout(5):
                    result = await self.observe(s, params)
                    if epoch != s.input_epoch or s.unavailable or s.locked_out:
                        raise Refusal("cancelled_by_user", "The user took control.")
                    return result
            finally:
                s.observing = False
                if s.state == State.IDLE and epoch == s.input_epoch:
                    s.frame = s.meta = s.image = None
                    s.fresh.clear()
        annotate = isinstance(params, Annotate)
        if not annotate and s.cfg.mode == "guide":
            raise Refusal("invalid_params", "Switch to Act for desktop control.")
        s.standby_goal = s.state == State.IDLE
        s.mcp_request = req.id
        s.annotating = annotate
        before = set(s.annotations)
        try:
            async with asyncio.timeout(60 if annotate else params.timeout_s):
                goal = params.goal
                if annotate and params.instruction:
                    goal += "\n" + params.instruction
                outcome = await s.begin(goal, source=req.meta.source)
                if not outcome:
                    raise Refusal("cancelled_by_user", "The user took control.")
                task = s.task
                if task:
                    await asyncio.gather(asyncio.shield(task), return_exceptions=True)
                result = outcome.result
                if not result or result.code in {"barge_in", "user_override"}:
                    raise Refusal("cancelled_by_user", "The user took control.")
                if annotate:
                    return {
                        "status": result.status,
                        "summary": result.message,
                        "annotations_added": len(set(s.annotations) - before),
                    }
                return {
                    "status": result.status,
                    "summary": result.message,
                    "actions_taken": result.actions,
                    "outcome": result.code,
                    "cancelled_by_user": False,
                }
        except (asyncio.CancelledError, TimeoutError):
            if s.mcp_request == req.id and not s.closed:
                await s.interrupt(State.LISTENING, "mcp_cancel")
            raise
        finally:
            if s.mcp_request == req.id:
                s.release_mcp()

    async def standby_query(self, s, kind):
        # No screenshot basis exists before the first capture. Use a fresh,
        # correlated read-only query without modifying the planner's AX cache.
        key = str(uuid4())
        future = asyncio.get_running_loop().create_future()
        waiting = (key, kind, future)
        s.discovery.waiting = waiting
        try:
            await s.send(
                "introspect.request",
                kind=kind,
                request_id=key,
                all_roles=True,
                depth=5,
                max_items=40,
            )
            return await asyncio.wait_for(future, 1.0)
        finally:
            if s.discovery.waiting is waiting:
                s.discovery.waiting = None

    async def standby_ax(self, s, ocr):
        result = await self.standby_query(s, "ax_subtree")
        if result.status == "error":
            # Swift's introspection service needs a frame basis. Only these
            # stale/missing-basis errors can be repaired by a one-shot capture.
            if result.error in {
                "no frame has been sent yet",
                "frontmost app changed since the last frame",
            }:
                return None
            raise Refusal(
                "lockout_active", "Window inspection unavailable or protected."
            )
        app = result.app
        if not app:
            return None
        secrets = s.recorder.secrets
        visible = []
        protected = False
        for row in result.items[:40]:
            if (
                row.get("secure")
                or row.get("redacted")
                or row.get("role") == "AXSecureTextField"
                or row.get("value") == "[SECURE_FIELD]"
            ):
                protected = True
                continue
            visible.append(
                " ".join(
                    row[k]
                    for k in ("role", "label", "value")
                    if isinstance(row.get(k), str)
                )[:512]
            )
        data = {
            "active_app": sanitized(app.name, secrets),
            "bundle_id": sanitized(app.bundle_id, secrets),
            "window_title": sanitized(app.window_title, secrets),
            "ax_summary": sanitized("\n".join(visible)[:4096], secrets),
            "observation_id": result.request_id,
        }
        if (
            ocr
            and not protected
            and result.complete
            and not s.unavailable
            and not s.locked_out
        ):
            text = await self.standby_query(s, "visual_ocr")
            if text.status != "error" and text.app == app:
                data["ocr_text"] = sanitized(
                    "\n".join(
                        item["text"]
                        for item in text.items[:40]
                        if not item.get("secure")
                        and not item.get("redacted")
                        and isinstance(item.get("text"), str)
                    ),
                    secrets,
                )[:4096]
        return data

    async def observe(self, s, params):
        if (
            s.state == State.IDLE
            and s.cfg.display is None
            and not params.include_screenshot
            and "app_introspection" in s.capabilities
        ):
            try:
                view = await self.standby_ax(s, params.include_ocr)
            except TimeoutError:
                view = None
            if view is not None:
                return view
            if s.state != State.IDLE or s.locked_out or s.unavailable:
                raise Refusal("cancelled_by_user", "The user took control.")
        frame = await s.capture("observe")
        if not frame:
            raise TimeoutError
        meta, raw = frame
        secrets = s.recorder.secrets
        data = snapshot(meta, secrets)
        if not data or s.unavailable:
            raise Refusal("lockout_active", "Window is protected.")
        if (
            params.include_screenshot
            and not meta.redacted_regions
            and not any(e.secure for e in meta.ax_elements)
        ):
            data["screenshot_b64"] = base64.b64encode(raw).decode()
        if params.include_ocr and "app_introspection" in s.capabilities:
            s.observed = meta
            try:
                result = await s.discovery.inspect(s, "visual_ocr", ReadText())
                if result.startswith("{"):
                    data["ocr_text"] = sanitized(
                        "\n".join(
                            str(i.get("text", "")) for i in json.loads(result)["items"]
                        ),
                        secrets,
                    )[:4096]
            finally:
                if s.observed is meta:
                    s.observed = None
        return data
