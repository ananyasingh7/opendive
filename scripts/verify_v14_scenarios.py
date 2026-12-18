#!/usr/bin/env python3
# ABOUTME: Non-destructive end-to-end verifier for OpenDive v1.4 <-> Hermes bridge.
# ABOUTME: Checks local binaries, live daemon MCP broker, optional --live-app and --live-openrouter.
"""Live end-to-end scenario verifier for OpenDive v1.4.

Usage:
    uv run --offline --project daemon python scripts/verify_v14_scenarios.py
    uv run --offline --project daemon python scripts/verify_v14_scenarios.py --live-app
    uv run --offline --project daemon python scripts/verify_v14_scenarios.py --live-openrouter

Never reads ``~/.hermes/.env`` or ``auth.json``, never prints secrets, and never
clicks, types, or wakes the microphone on the user's desktop.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import secrets
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any
from uuid import uuid4

REPO_ROOT = Path(__file__).resolve().parents[1]
SETUP_SCRIPT = REPO_ROOT / "scripts" / "setup_hermes_bridge.py"
DEFAULT_MCP_BIN = REPO_ROOT / "daemon" / ".venv" / "bin" / "opendive-mcp"
DEFAULT_DAEMON_BIN = REPO_ROOT / "daemon" / ".venv" / "bin" / "opendive-daemon"
DEFAULT_SOCKET_PATH = (
    Path.home() / "Library" / "Application Support" / "OpenDive" / "mcp-broker.sock"
)
DECISIONS_URL = "https://openrouter.ai/api/v1/decisions"
EXPECTED_TOOLS = [
    "desktop_observe",
    "desktop_annotate",
    "desktop_run_goal",
    "desktop_status",
    "desktop_cancel",
]


def _run_mcp(
    mcp_bin: Path,
    messages: list[dict[str, Any]],
    *,
    env_overrides: dict[str, str] | None = None,
    timeout_s: float = 15.0,
) -> list[dict[str, Any]]:
    env = os.environ.copy()
    if env_overrides:
        env.update(env_overrides)
    stdin_text = "".join(json.dumps(m) + "\n" for m in messages)
    proc = subprocess.run(
        [str(mcp_bin)],
        input=stdin_text,
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout_s,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"opendive-mcp exited {proc.returncode}: {proc.stderr.strip()}"
        )
    return [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]


def _mcp_tool_call(
    mcp_bin: Path,
    socket_path: Path,
    tool: str,
    arguments: dict[str, Any],
    *,
    extra_env: dict[str, str] | None = None,
) -> dict[str, Any]:
    env = {"OPENDIVE_MCP_SOCKET": str(socket_path)}
    if extra_env:
        env.update(extra_env)
    replies = _run_mcp(
        mcp_bin,
        [
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {"name": tool, "arguments": arguments},
            }
        ],
        env_overrides=env,
    )
    return replies[0]["result"]


def _ok(label: str, detail: str = "") -> None:
    suffix = f" — {detail}" if detail else ""
    print(f"[PASS] {label}{suffix}")


def _info(label: str, detail: str = "") -> None:
    suffix = f" — {detail}" if detail else ""
    print(f"[INFO] {label}{suffix}")


def _fail(label: str, detail: str) -> None:
    print(f"[FAIL] {label} — {detail}")


def check_setup_status() -> bool:
    proc = subprocess.run(
        [sys.executable, str(SETUP_SCRIPT), "--status", "--json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        _fail("setup_hermes_bridge --status", proc.stderr.strip())
        return False
    status = json.loads(proc.stdout)
    _ok(
        "setup_hermes_bridge --status",
        f"mcp_configured={status['opendive_mcp_configured']} "
        f"api_listening={status['api_server_listening']} "
        f"api_isolated={status['api_server_isolated']}",
    )
    if not status["api_server_listening"]:
        _info("Hermes API server", status["note"])
    return True


def check_mcp_binary(mcp_bin: Path) -> bool:
    if not (mcp_bin.exists() and os.access(mcp_bin, os.X_OK)):
        _fail("opendive-mcp binary", f"not executable: {mcp_bin}")
        return False
    replies = _run_mcp(
        mcp_bin,
        [
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2024-11-05"},
            },
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        ],
    )
    by_id = {r["id"]: r for r in replies}
    tools = [t["name"] for t in by_id[2]["result"]["tools"]]
    if tools != EXPECTED_TOOLS:
        _fail("opendive-mcp tools/list", f"expected {EXPECTED_TOOLS}, got {tools}")
        return False
    _ok("opendive-mcp initialize + tools/list", f"{len(tools)} tools ready")
    return True


async def _verify_packaged_daemon_async(daemon_bin: Path, mcp_bin: Path) -> bool:
    import websockets

    token = secrets.token_hex(32)
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="odv-") as short_dir:
        os.chmod(short_dir, 0o700)
        sock = Path(short_dir) / "b.sock"
        env = os.environ.copy()
        env["OPENDIVE_MCP_SOCKET"] = str(sock)
        # Ensure we never inherit an API key into the offline smoke daemon.
        env["OPENROUTER_API_KEY"] = ""
        proc = await asyncio.create_subprocess_exec(
            str(daemon_bin),
            "--port",
            "0",
            "--token-stdin",
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            env=env,
        )
        try:
            assert proc.stdin and proc.stdout
            launch = json.dumps({"token": token, "openrouter_api_key": ""}) + "\n"
            proc.stdin.write(launch.encode("utf-8"))
            await proc.stdin.drain()
            ready_line = await asyncio.wait_for(proc.stdout.readline(), timeout=10.0)
            text = ready_line.decode("utf-8").strip()
            if not text.startswith("OPENDIVE_READY "):
                _fail("opendive-daemon ready", f"unexpected stdout: {text!r}")
                return False
            info = json.loads(text.removeprefix("OPENDIVE_READY "))
            caps = set(info.get("capabilities") or [])
            if info.get("protocol_version") != 1 or not (
                {"hermes_bridge", "mcp_broker"} <= caps
            ):
                _fail("opendive-daemon capabilities", f"got {info}")
                return False
            _ok(
                "opendive-daemon OPENDIVE_READY",
                f"port={info['port']} caps={len(caps)} (v1.4 present)",
            )

            uri = f"ws://{info['host']}:{info['port']}/ws"
            headers = {"Authorization": f"Bearer {token}"}
            async with websockets.connect(uri, additional_headers=headers) as ws:
                start_msg = {
                    "type": "session.start",
                    "id": str(uuid4()),
                    "ts": int(time.time() * 1000),
                    "payload": {
                        "mode": "act",
                        "speed": "normal",
                        "display": {
                            "id": 1,
                            "name": "Verifier",
                            "width": 1280,
                            "height": 720,
                            "scale": 1.0,
                        },
                        "ptt_enabled": False,
                        "tts_enabled": False,
                        "capabilities": list(caps),
                        "hermes_enabled": False,
                    },
                }
                await ws.send(json.dumps(start_msg))

                # Wait briefly for the 0600 MCP broker socket to appear.
                for _ in range(40):
                    if sock.exists():
                        break
                    await asyncio.sleep(0.05)
                if not sock.exists():
                    _fail("opendive-daemon MCP socket", f"missing at {sock}")
                    return False
                mode = stat.S_IMODE(sock.stat().st_mode)
                if mode != 0o600:
                    _fail(
                        "opendive-daemon MCP socket mode",
                        f"expected 0o600 got {oct(mode)}",
                    )
                    return False
                _ok("opendive-daemon MCP socket", f"{sock} mode=0o600")

                r_status = await asyncio.to_thread(
                    _mcp_tool_call, mcp_bin, sock, "desktop_status", {}
                )
                status_body = json.loads(r_status["content"][0]["text"])
                if r_status["isError"] or status_body.get("connected") is not True:
                    _fail("packaged desktop_status", str(r_status))
                    return False
                _ok("packaged desktop_status", f"state={status_body['state']}")

                r_loop = await asyncio.to_thread(
                    _mcp_tool_call,
                    mcp_bin,
                    sock,
                    "desktop_run_goal",
                    {"goal": "loop test"},
                    extra_env={"OPENDIVE_HOP_COUNT": "1"},
                )
                if (
                    not r_loop["isError"]
                    or "loop_guard_exceeded" not in (r_loop["content"][0]["text"])
                ):
                    _fail("packaged loop_guard_exceeded", str(r_loop))
                    return False
                _ok("packaged loop_guard_exceeded", "hop_count=1 rejected")

            # Send stdin EOF and confirm clean exit + socket unlink.
            proc.stdin.close()
            await asyncio.wait_for(proc.wait(), timeout=5.0)
            if sock.exists():
                _fail("opendive-daemon cleanup", f"socket left behind: {sock}")
                return False
            _ok("opendive-daemon clean EOF shutdown", "socket unlinked")
            return True
        finally:
            if proc.returncode is None:
                proc.kill()
                await proc.wait()


def check_live_app(mcp_bin: Path, socket_path: Path) -> bool:
    if not socket_path.exists():
        _fail("live-app socket", f"missing at {socket_path}")
        return False
    mode = stat.S_IMODE(socket_path.stat().st_mode)
    if mode != 0o600:
        _fail("live-app socket mode", f"expected 0o600 got {oct(mode)}")
        return False

    r_status = _mcp_tool_call(mcp_bin, socket_path, "desktop_status", {})
    if r_status["isError"]:
        _fail("live-app desktop_status", r_status["content"][0]["text"])
        return False
    status = json.loads(r_status["content"][0]["text"])
    if (
        status.get("connected") is not True
        or status.get("state") != "IDLE"
        or status.get("input_lease_owner") is not None
    ):
        _fail("live-app desktop_status", f"unexpected status: {status}")
        return False
    _ok("live-app desktop_status", "connected=true state=IDLE lease=null")

    r_obs = _mcp_tool_call(
        mcp_bin,
        socket_path,
        "desktop_observe",
        {"include_screenshot": False, "include_ocr": False},
    )
    if r_obs["isError"]:
        _fail("live-app desktop_observe", r_obs["content"][0]["text"])
        return False
    obs = json.loads(r_obs["content"][0]["text"])
    if not obs.get("active_app") or not obs.get("observation_id"):
        _fail("live-app desktop_observe", f"incomplete observe payload: {obs}")
        return False
    _ok(
        "live-app desktop_observe",
        f"active_app={obs['active_app']!r} obs={obs['observation_id']}",
    )

    for label, env in (
        ("hop_count=1", {"OPENDIVE_HOP_COUNT": "1"}),
        ("origin_chain=opendive", {"OPENDIVE_ORIGIN_CHAIN": "opendive"}),
    ):
        res = _mcp_tool_call(
            mcp_bin,
            socket_path,
            "desktop_run_goal",
            {"goal": "recursion probe"},
            extra_env=env,
        )
        if not res["isError"] or "loop_guard_exceeded" not in res["content"][0]["text"]:
            _fail(f"live-app loop guard ({label})", str(res))
            return False
        _ok(f"live-app loop guard ({label})", "rejected")
    return True


def check_live_openrouter() -> bool:
    import httpx

    from opendive_daemon.decisions import DEFAULT_MODEL, QUESTIONS

    api_key = os.environ.get("OPENROUTER_API_KEY", "").strip()
    if not api_key:
        _fail("live-openrouter", "OPENROUTER_API_KEY is not exported in environment")
        return False

    model = os.environ.get("OPENDIVE_DECISION_MODEL", "").strip() or DEFAULT_MODEL
    cases = [
        (
            "ambient_tv",
            "Did you see that goal in the second half?",
            [],
            lambda p, r, ns, ins: p < 0.50,
            "addressed<0.50",
        ),
        (
            "screen_gui",
            "Open Calendar and add lunch tomorrow at 1 PM",
            [],
            lambda p, r, ns, ins: r == "screen_gui",
            "route=screen_gui",
        ),
        (
            "hermes_background",
            "Research the top 3 Thunderbolt 5 docks under $300 and write a comparison",
            [],
            lambda p, r, ns, ins: r == "hermes_background",
            "route=hermes_background",
        ),
        (
            "hybrid",
            "Check my notes from last week and draft a reply to this email here",
            [],
            lambda p, r, ns, ins: (
                r == "hybrid_screen_to_hermes" and ns >= 0.5 and ins >= 0.5
            ),
            "route=hybrid+ctx+insert",
        ),
        (
            "steer_active_job",
            "Actually only include docks with 140W charging",
            [{"job_id": "job-1", "title": "Thunderbolt 5 docks comparison"}],
            lambda p, r, ns, ins: r == "steer_active_job",
            "route=steer_active_job",
        ),
        (
            "cancel_active_job",
            "Cancel that research job",
            [{"job_id": "job-1", "title": "Thunderbolt 5 docks comparison"}],
            lambda p, r, ns, ins: r == "cancel_active_job",
            "route=cancel_active_job",
        ),
    ]

    all_ok = True
    total_cost = 0.0
    print(f"OpenRouter Decisions live check (model={model}):")
    with httpx.Client(trust_env=False, timeout=5.0) as client:
        for name, utterance, active_jobs, predicate, expected in cases:
            state = {
                "utterance": utterance,
                "active_app": "Mail" if name == "hybrid" else "Desktop",
                "active_hermes_jobs": active_jobs,
            }
            body = {
                "model": model,
                "state": json.dumps(state, separators=(",", ":")),
                "questions": QUESTIONS,
            }
            t0 = time.monotonic()
            resp = client.post(
                DECISIONS_URL,
                headers={"Authorization": f"Bearer {api_key}"},
                json=body,
            )
            elapsed_ms = (time.monotonic() - t0) * 1000
            resp.raise_for_status()
            data = resp.json()
            answers = data["answers"]
            p = float(answers["addressed_to_assistant"]["noul"])
            route = str(answers["route"]["choice"])
            ns = float(answers["needs_screen_context"]["noul"])
            ins = float(answers["insert_into_active_app"]["noul"])
            cost = float((data.get("usage") or {}).get("cost") or 0.0)
            total_cost += cost
            passed = predicate(p, route, ns, ins)
            all_ok = all_ok and passed
            detail = (
                f"{elapsed_ms:.0f}ms p={p:.2f} route={route} "
                f"ctx={ns:.2f} ins={ins:.2f} cost=${cost:.6f} (expect {expected})"
            )
            (_ok if passed else _fail)(f"decision:{name}", detail)
    print(f"Total Decisions cost: ${total_cost:.6f}")
    return all_ok


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="OpenDive v1.4 scenario verifier.")
    parser.add_argument(
        "--live-app",
        action="store_true",
        help="Run read-only MCP checks against running OpenDive.app.",
    )
    parser.add_argument(
        "--live-openrouter",
        action="store_true",
        help="Call OpenRouter Decisions on 6 routing utterances (uses OPENROUTER_API_KEY).",
    )
    parser.add_argument(
        "--socket",
        type=Path,
        default=Path(
            os.environ.get("OPENDIVE_MCP_SOCKET") or str(DEFAULT_SOCKET_PATH)
        ).expanduser(),
        help="MCP broker Unix socket path for --live-app.",
    )
    parser.add_argument("--mcp-bin", type=Path, default=DEFAULT_MCP_BIN)
    parser.add_argument("--daemon-bin", type=Path, default=DEFAULT_DAEMON_BIN)
    args = parser.parse_args(argv)

    ok = True
    ok = check_setup_status() and ok
    ok = check_mcp_binary(args.mcp_bin) and ok
    if not (args.daemon_bin.exists() and os.access(args.daemon_bin, os.X_OK)):
        _fail("opendive-daemon binary", f"not executable: {args.daemon_bin}")
        ok = False
    else:
        ok = (
            asyncio.run(_verify_packaged_daemon_async(args.daemon_bin, args.mcp_bin))
            and ok
        )

    if args.live_app:
        ok = check_live_app(args.mcp_bin, args.socket) and ok
    if args.live_openrouter:
        ok = check_live_openrouter() and ok

    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
