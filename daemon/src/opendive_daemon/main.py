import argparse
import asyncio
import json
import logging
import os
import secrets
import socket
import sys
import threading
from pathlib import Path

import uvicorn
from dotenv import dotenv_values
from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from pydantic import Field

from .protocol import CAPABILITIES, Schema, Settings, parse, unpack
from .state import Session

HOST = "127.0.0.1"
TIMEOUT = 8.0
LOG = logging.getLogger(__name__)


class Launch(Schema):
    token: str = Field(pattern="^[a-fA-F0-9]{64}$", repr=False)
    openrouter_api_key: str = Field(repr=False)
    hermes_api_key: str = Field(default="", repr=False)


def create_app(token, api_key="", session_factory=Session, *, hermes_api_key=""):
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None)
    app.state.shutdown = asyncio.Event()
    app.state.deadline = None
    app.state.connected = False

    @app.websocket("/ws")
    async def websocket(ws: WebSocket):
        auth = ws.headers.getlist("authorization")
        if (
            len(auth) != 1
            or not secrets.compare_digest(auth[0].encode(), b"Bearer " + token.encode())
            or any(ws.headers.getlist("origin"))
            or app.state.connected
        ):
            await ws.close(code=1008)
            return
        app.state.connected = True
        loop = asyncio.get_running_loop()
        app.state.deadline = loop.time() + TIMEOUT
        session = session_factory(ws, Settings(openrouter_api_key=api_key))
        session.hermes_api_key = hermes_api_key
        session.recorder.protect(token, api_key, hermes_api_key)
        app.state.session = session
        try:
            await ws.accept()
            await session.open()
            while True:
                message = await ws.receive()
                if message["type"] == "websocket.disconnect":
                    break
                if message.get("bytes") is not None:
                    await session.binary(*unpack(message["bytes"]))
                    continue
                event, payload = parse(message["text"])
                if event == "ping":
                    app.state.deadline = loop.time() + TIMEOUT
                    await session.send("pong")
                else:
                    await session.handle(event, payload, raw=message["text"])
        except ValueError as exc:
            session.recorder.event("ipc.error", code=1007, error=type(exc).__name__)
            LOG.warning("Closing WebSocket (1007): %s", type(exc).__name__)
            await ws.close(code=1007)
        except WebSocketDisconnect:
            pass
        finally:
            app.state.session = None
            await session.close()
            app.state.connected = False

    return app


async def run(port, launch):
    key = (
        launch.openrouter_api_key
        or os.getenv("OPENROUTER_API_KEY")
        or dotenv_values(Path.cwd() / ".env").get("OPENROUTER_API_KEY", "")
    )
    app = create_app(launch.token, key or "", hermes_api_key=launch.hermes_api_key)
    loop = asyncio.get_running_loop()

    def watch_stdin():
        while os.read(0, 4096):
            pass
        if not loop.is_closed():
            loop.call_soon_threadsafe(app.state.shutdown.set)

    threading.Thread(target=watch_stdin, daemon=True).start()
    with socket.socket() as sock:
        sock.bind((HOST, port))
        sock.listen()
        config = uvicorn.Config(
            app,
            access_log=False,
            log_level="warning",
            ws="wsproto",
            ws_ping_interval=None,
            timeout_graceful_shutdown=0.6,
        )
        server = uvicorn.Server(config)
        task = asyncio.create_task(server.serve(sockets=[sock]))
        while not server.started and not task.done():
            await asyncio.sleep(0.005)
        if task.done():
            return await task
        info = {
            "host": HOST,
            "port": sock.getsockname()[1],
            "protocol_version": 1,
            "capabilities": CAPABILITIES,
        }
        print("OPENDIVE_READY " + json.dumps(info, separators=(",", ":")), flush=True)
        app.state.deadline = loop.time() + TIMEOUT
        while not task.done() and loop.time() < app.state.deadline:
            try:
                await asyncio.wait_for(app.state.shutdown.wait(), 0.05)
                break
            except TimeoutError:
                pass
        if loop.time() >= app.state.deadline and (
            session := getattr(app.state, "session", None)
        ):
            session.recorder.event("heartbeat.timeout", timeout_s=TIMEOUT)
        server.should_exit = True
        await task


def main():
    # Keep stdout reserved for the single OPENDIVE_READY handshake.
    logging.basicConfig(
        stream=sys.stderr, format="%(asctime)s %(levelname)s %(name)s %(message)s"
    )
    logging.getLogger("opendive_daemon").setLevel(logging.INFO)
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--token-stdin", action="store_true", required=True)
    args = parser.parse_args()
    try:
        launch = Launch.model_validate_json(sys.stdin.buffer.readline(65537))
    except ValueError:
        parser.error("Invalid launch credentials")
    from .server import serve

    asyncio.run(serve(args.port, launch, run))


if __name__ == "__main__":
    main()
