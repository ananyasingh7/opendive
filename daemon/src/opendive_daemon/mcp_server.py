# ABOUTME: Standalone zero-dependency stdio MCP server forwarding to OpenDive's local broker.
# ABOUTME: Speaks JSON-RPC 2.0 MCP on stdin/stdout and NDJSON over a 0600 Unix domain socket.
"""Standalone stdio MCP entrypoint for OpenDive (`opendive-mcp`).

Logs strictly to ``stderr`` so ``stdout`` carries only valid line-delimited
JSON-RPC 2.0 MCP messages. All desktop tool calls are forwarded over the local
``0600`` Unix domain socket broker defined in ``docs/IPC_CONTRACT.md`` §7.
"""

from __future__ import annotations

import asyncio
import json
import os
import sys
from pathlib import Path
from typing import Any
from uuid import uuid4

PROTOCOL_VERSION = "2024-11-05"
SERVER_NAME = "opendive-mcp"
SERVER_VERSION = "0.0.3"
DEFAULT_SOCKET_PATH = (
    Path.home() / "Library" / "Application Support" / "OpenDive" / "mcp-broker.sock"
)
DEFAULT_TIMEOUT_S = 30.0
RUN_GOAL_DEFAULT_TIMEOUT_S = 120
RUN_GOAL_GRACE_S = 15.0
STREAM_LIMIT_BYTES = 16 * 1024 * 1024  # Support base64 screenshots safely.
ALLOWED_SOURCES = ("hermes_cli", "hermes_webui", "hermes_cron", "mcp")

TOOLS: list[dict[str, Any]] = [
    {
        "name": "desktop_observe",
        "description": (
            "Read-only snapshot of the active macOS window and accessibility tree "
            "(optional OCR text or redacted screenshot)."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "include_screenshot": {
                    "type": "boolean",
                    "default": False,
                    "description": "Include base64 redacted screenshot bytes.",
                },
                "include_ocr": {
                    "type": "boolean",
                    "default": False,
                    "description": "Run on-device Vision OCR on the active frame.",
                },
            },
        },
    },
    {
        "name": "desktop_annotate",
        "description": (
            "Guide-mode visual annotation only (highlights, arrows, callouts). "
            "Never clicks, drags, or types."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["goal"],
            "properties": {
                "goal": {
                    "type": "string",
                    "minLength": 1,
                    "description": "What to highlight or explain on screen.",
                },
                "instruction": {
                    "type": "string",
                    "description": "Optional additional visual guidance instruction.",
                },
            },
        },
    },
    {
        "name": "desktop_run_goal",
        "description": (
            "Acquire OpenDive's single input lease and run a bounded autonomous "
            "desktop goal. Esc+Esc or physical mouse/keyboard takeover always aborts "
            "and reports cancelled_by_user."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "required": ["goal"],
            "properties": {
                "goal": {
                    "type": "string",
                    "minLength": 1,
                    "description": "Concrete desktop goal for OpenDive to execute.",
                },
                "timeout_s": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 600,
                    "default": RUN_GOAL_DEFAULT_TIMEOUT_S,
                    "description": "Execution timeout in seconds.",
                },
                "source": {
                    "type": "string",
                    "enum": list(ALLOWED_SOURCES),
                    "description": "Optional caller origin override for broker meta.",
                },
            },
        },
    },
    {
        "name": "desktop_status",
        "description": (
            "Read-only status of the OpenDive desktop bridge, input lease owner, "
            "mode, active job count, and post-stop lockout."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {},
        },
    },
    {
        "name": "desktop_cancel",
        "description": (
            "Immediately abort any active OpenDive desktop goal and release the "
            "input lease."
        ),
        "inputSchema": {
            "type": "object",
            "additionalProperties": False,
            "properties": {
                "reason": {
                    "type": "string",
                    "default": "mcp_cancel",
                    "description": "Optional cancellation reason.",
                },
            },
        },
    },
]

TOOL_NAMES = frozenset(tool["name"] for tool in TOOLS)


def _log(message: str) -> None:
    print(f"[{SERVER_NAME}] {message}", file=sys.stderr, flush=True)


def resolve_socket_path(env: dict[str, str] | None = None) -> Path:
    source = os.environ if env is None else env
    raw = source.get("OPENDIVE_MCP_SOCKET", "").strip()
    return Path(raw).expanduser() if raw else DEFAULT_SOCKET_PATH


def _resolve_source(
    explicit: str | None = None, env: dict[str, str] | None = None
) -> str:
    env_map = os.environ if env is None else env
    candidate = (explicit or env_map.get("OPENDIVE_MCP_SOURCE") or "mcp").strip()
    if candidate in ALLOWED_SOURCES:
        return candidate
    _log(f"unknown source {candidate!r}; falling back to 'mcp'")
    return "mcp"


def _resolve_origin_chain(env: dict[str, str] | None = None) -> list[str]:
    env_map = os.environ if env is None else env
    raw = env_map.get("OPENDIVE_ORIGIN_CHAIN", "").strip()
    if not raw:
        return []
    if raw.startswith("["):
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            _log("invalid JSON in OPENDIVE_ORIGIN_CHAIN; treating as comma-separated")
        else:
            if isinstance(parsed, list):
                return [str(item).strip() for item in parsed if str(item).strip()]
    return [part.strip() for part in raw.split(",") if part.strip()]


def _resolve_hop_count(env: dict[str, str] | None = None) -> int:
    env_map = os.environ if env is None else env
    raw = env_map.get("OPENDIVE_HOP_COUNT", "").strip()
    if not raw:
        return 0
    try:
        return int(raw)
    except ValueError:
        _log(f"invalid OPENDIVE_HOP_COUNT {raw!r}; defaulting to 0")
        return 0


def _resolve_timeout_s(
    method: str, params: dict[str, Any], env: dict[str, str] | None = None
) -> float:
    env_map = os.environ if env is None else env
    raw_override = env_map.get("OPENDIVE_MCP_TIMEOUT_S", "").strip()
    if raw_override:
        try:
            val = float(raw_override)
            if val > 0:
                return val
        except ValueError:
            _log(f"invalid OPENDIVE_MCP_TIMEOUT_S {raw_override!r}; using default")
    if method == "desktop_run_goal":
        goal_timeout = params.get("timeout_s", RUN_GOAL_DEFAULT_TIMEOUT_S)
        return float(goal_timeout) + RUN_GOAL_GRACE_S
    return DEFAULT_TIMEOUT_S


def _tool_error(code: str, message: str) -> dict[str, Any]:
    payload = {
        "ok": False,
        "error": {"code": code, "message": message},
    }
    return {
        "content": [
            {
                "type": "text",
                "text": f"{code}: {message}\n{json.dumps(payload, sort_keys=True)}",
            }
        ],
        "isError": True,
    }


def _tool_ok(result: dict[str, Any]) -> dict[str, Any]:
    return {
        "content": [
            {
                "type": "text",
                "text": json.dumps(result, indent=2, sort_keys=True),
            }
        ],
        "isError": False,
    }


def _validate_tool_args(
    name: str, arguments: Any
) -> tuple[dict[str, Any], str | None, str | None]:
    """Validate MCP tool arguments and return (broker_params, source_override, error)."""
    if not isinstance(arguments, dict):
        return {}, None, "Tool arguments must be a JSON object."

    if name == "desktop_observe":
        allowed = {"include_screenshot", "include_ocr"}
        extra = set(arguments) - allowed
        if extra:
            return {}, None, f"Unexpected parameter(s): {sorted(extra)}"
        params: dict[str, Any] = {}
        for key in allowed:
            if key in arguments:
                if not isinstance(arguments[key], bool):
                    return {}, None, f"Parameter '{key}' must be a boolean."
                params[key] = arguments[key]
        params.setdefault("include_screenshot", False)
        params.setdefault("include_ocr", False)
        return params, None, None

    if name == "desktop_annotate":
        allowed = {"goal", "instruction"}
        extra = set(arguments) - allowed
        if extra:
            return {}, None, f"Unexpected parameter(s): {sorted(extra)}"
        goal = arguments.get("goal")
        if not isinstance(goal, str) or not goal.strip():
            return {}, None, "Parameter 'goal' must be a non-empty string."
        params = {"goal": goal}
        if "instruction" in arguments and arguments["instruction"] is not None:
            if not isinstance(arguments["instruction"], str):
                return {}, None, "Parameter 'instruction' must be a string."
            params["instruction"] = arguments["instruction"]
        return params, None, None

    if name == "desktop_run_goal":
        allowed = {"goal", "timeout_s", "source"}
        extra = set(arguments) - allowed
        if extra:
            return {}, None, f"Unexpected parameter(s): {sorted(extra)}"
        goal = arguments.get("goal")
        if not isinstance(goal, str) or not goal.strip():
            return {}, None, "Parameter 'goal' must be a non-empty string."
        timeout_s = arguments.get("timeout_s", RUN_GOAL_DEFAULT_TIMEOUT_S)
        if isinstance(timeout_s, bool) or not isinstance(timeout_s, int):
            return {}, None, "Parameter 'timeout_s' must be an integer."
        if timeout_s < 1 or timeout_s > 600:
            return {}, None, "Parameter 'timeout_s' must be between 1 and 600."
        source_override: str | None = None
        if "source" in arguments and arguments["source"] is not None:
            raw_source = arguments["source"]
            if not isinstance(raw_source, str) or raw_source not in ALLOWED_SOURCES:
                return (
                    {},
                    None,
                    f"Parameter 'source' must be one of {list(ALLOWED_SOURCES)}.",
                )
            source_override = raw_source
        return {"goal": goal, "timeout_s": timeout_s}, source_override, None

    if name == "desktop_status":
        if arguments:
            return {}, None, f"Unexpected parameter(s): {sorted(arguments)}"
        return {}, None, None

    if name == "desktop_cancel":
        allowed = {"reason"}
        extra = set(arguments) - allowed
        if extra:
            return {}, None, f"Unexpected parameter(s): {sorted(extra)}"
        reason = arguments.get("reason", "mcp_cancel")
        if reason is None:
            reason = "mcp_cancel"
        if not isinstance(reason, str):
            return {}, None, "Parameter 'reason' must be a string."
        return {"reason": reason}, None, None

    return {}, None, f"Unknown tool: {name!r}"


async def call_broker(
    method: str,
    params: dict[str, Any],
    *,
    source: str | None = None,
    socket_path: Path | None = None,
    timeout_s: float | None = None,
    env: dict[str, str] | None = None,
) -> dict[str, Any]:
    """Send one NDJSON request to the OpenDive MCP broker Unix socket."""
    path = resolve_socket_path(env) if socket_path is None else socket_path
    resolved_source = _resolve_source(source, env)
    origin_chain = _resolve_origin_chain(env)
    hop_count = _resolve_hop_count(env)
    deadline = (
        _resolve_timeout_s(method, params, env) if timeout_s is None else timeout_s
    )
    req_id = str(uuid4())
    envelope = {
        "id": req_id,
        "method": method,
        "params": params,
        "meta": {
            "source": resolved_source,
            "origin_chain": origin_chain,
            "hop_count": hop_count,
        },
    }

    writer: asyncio.StreamWriter | None = None
    try:
        reader, writer = await asyncio.wait_for(
            asyncio.open_unix_connection(str(path), limit=STREAM_LIMIT_BYTES),
            timeout=min(deadline, 5.0),
        )
        wire = json.dumps(envelope, separators=(",", ":")) + "\n"
        writer.write(wire.encode("utf-8"))
        await asyncio.wait_for(writer.drain(), timeout=min(deadline, 5.0))
        line = await asyncio.wait_for(reader.readline(), timeout=deadline)
    except TimeoutError:
        return _tool_error(
            "timeout",
            f"Timed out after {deadline:.1f}s waiting for OpenDive broker ({method}).",
        )
    except (FileNotFoundError, ConnectionRefusedError, PermissionError, OSError) as exc:
        detail = exc.strerror or str(exc) or exc.__class__.__name__
        return _tool_error(
            "app_disconnected",
            f"OpenDive daemon is not running or MCP broker socket is unavailable "
            f"at {path} ({detail}).",
        )
    except asyncio.LimitOverrunError:
        return _tool_error(
            "invalid_params",
            "OpenDive broker response exceeded maximum allowed frame size.",
        )
    finally:
        if writer is not None:
            writer.close()
            try:
                await writer.wait_closed()
            except OSError:
                pass

    if not line:
        return _tool_error(
            "app_disconnected",
            f"OpenDive MCP broker at {path} closed the connection without responding.",
        )

    try:
        response = json.loads(line.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        return _tool_error(
            "invalid_params",
            f"Invalid JSON received from OpenDive broker: {exc}",
        )

    if not isinstance(response, dict):
        return _tool_error(
            "invalid_params",
            "OpenDive broker returned a non-object response envelope.",
        )

    if response.get("ok") is True:
        result = response.get("result")
        return _tool_ok(result if isinstance(result, dict) else {"value": result})

    error = response.get("error")
    if isinstance(error, dict):
        code = str(error.get("code") or "invalid_params")
        message = str(error.get("message") or code)
    else:
        code = "invalid_params"
        message = "OpenDive broker returned an error without details."
    return _tool_error(code, message)


def _rpc_result(req_id: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def _rpc_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": code, "message": message},
    }


async def handle_message(
    raw_line: str,
    *,
    socket_path: Path | None = None,
    env: dict[str, str] | None = None,
) -> dict[str, Any] | None:
    """Process a single JSON-RPC 2.0 MCP line and return a response dict or None."""
    try:
        message = json.loads(raw_line)
    except json.JSONDecodeError as exc:
        return _rpc_error(None, -32700, f"Parse error: {exc.msg}")

    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
        req_id = message.get("id") if isinstance(message, dict) else None
        return _rpc_error(req_id, -32600, "Invalid JSON-RPC 2.0 request.")

    method = message.get("method")
    if not isinstance(method, str):
        return _rpc_error(
            message.get("id"), -32600, "Request 'method' must be a string."
        )

    # Notifications have no 'id' and must never emit a response.
    if "id" not in message:
        if method != "notifications/initialized":
            _log(f"ignoring notification: {method}")
        return None

    req_id = message["id"]
    params = message.get("params")
    if params is None:
        params = {}
    elif not isinstance(params, dict):
        return _rpc_error(req_id, -32602, "Request 'params' must be an object.")

    if method == "initialize":
        return _rpc_result(
            req_id,
            {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {
                    "name": SERVER_NAME,
                    "version": SERVER_VERSION,
                },
            },
        )

    if method == "ping":
        return _rpc_result(req_id, {})

    if method == "tools/list":
        return _rpc_result(req_id, {"tools": TOOLS})

    if method == "tools/call":
        name = params.get("name")
        if not isinstance(name, str) or name not in TOOL_NAMES:
            return _rpc_result(
                req_id, _tool_error("invalid_params", f"Unknown tool: {name!r}")
            )
        arguments = params.get("arguments")
        if arguments is None:
            arguments = {}
        broker_params, source_override, error_msg = _validate_tool_args(name, arguments)
        if error_msg is not None:
            return _rpc_result(req_id, _tool_error("invalid_params", error_msg))
        result = await call_broker(
            name,
            broker_params,
            source=source_override,
            socket_path=socket_path,
            env=env,
        )
        return _rpc_result(req_id, result)

    return _rpc_error(req_id, -32601, f"Method not found: {method}")


async def serve_stdio(
    *,
    socket_path: Path | None = None,
    env: dict[str, str] | None = None,
) -> None:
    """Read line-delimited JSON-RPC from stdin and write responses to stdout."""
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=STREAM_LIMIT_BYTES)
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin.buffer)

    while True:
        raw_bytes = await reader.readline()
        if not raw_bytes:
            break
        line = raw_bytes.decode("utf-8", errors="replace").strip()
        if not line:
            continue
        response = await handle_message(line, socket_path=socket_path, env=env)
        if response is not None:
            sys.stdout.write(json.dumps(response, separators=(",", ":")) + "\n")
            sys.stdout.flush()


def main() -> None:
    try:
        asyncio.run(serve_stdio())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
