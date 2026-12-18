#!/usr/bin/env python3
# ABOUTME: Safe, secret-free helper to configure Hermes v1.0.3 <-> OpenDive local bridge.
# ABOUTME: Supports --status, --dry-run, and --apply on ~/.hermes/config.yaml only.
"""Safe, secret-free Hermes bridge configuration helper.

Reads and updates ONLY the specified ``config.yaml`` (default:
``~/.hermes/config.yaml``). Never reads ``~/.hermes/.env``, ``auth.json``, or
prints secret values. Preserves all unrelated keys, comments, and formatting.
"""

from __future__ import annotations

import argparse
import difflib
import json
import os
import re
import socket
import stat
import sys
from datetime import UTC, datetime
from pathlib import Path
from typing import Any
from urllib.parse import urlparse
from uuid import uuid4

try:
    import yaml
except ImportError:  # pragma: no cover - PyYAML ships in daemon/.venv
    yaml = None

DEFAULT_CONFIG_PATH = Path.home() / ".hermes" / "config.yaml"
DEFAULT_API_URL = "http://127.0.0.1:8642"
DEFAULT_SOCKET_PATH = (
    Path.home() / "Library" / "Application Support" / "OpenDive" / "mcp-broker.sock"
)
REPO_ROOT = Path(__file__).resolve().parents[1]
SECRET_KEY_RE = re.compile(
    r"^(\s*(?:-\s*)?[A-Za-z0-9_.-]*(?:key|token|secret|password|authorization|bearer)"
    r"[A-Za-z0-9_.-]*\s*:\s*)(.+)$",
    re.IGNORECASE,
)


def _indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _is_blank_or_comment(line: str) -> bool:
    stripped = line.strip()
    return not stripped or stripped.startswith("#")


def _find_key_line(lines: list[str], key: str, start: int, end: int, indent: int):
    pattern = re.compile(rf"^{' ' * indent}{re.escape(key)}\s*:(.*)$")
    for idx in range(start, end):
        if pattern.match(lines[idx]):
            return idx
    return None


def _block_end(lines: list[str], start: int, end: int, parent_indent: int) -> int:
    """Return exclusive end index of a YAML mapping block nested under parent_indent."""
    idx = start + 1
    while idx < end:
        line = lines[idx]
        if _is_blank_or_comment(line):
            idx += 1
            continue
        if _indent_of(line) <= parent_indent:
            break
        idx += 1
    # Keep trailing blank lines outside the replaced block so spacing stays natural.
    while idx > start + 1 and not lines[idx - 1].strip():
        idx -= 1
    return idx


def _yaml_quote(value: str) -> str:
    return json.dumps(value)


UNSAFE_API_TOOLSETS = frozenset(
    {
        "computer_use",
        "cua_driver",
        "computer_use_tool",
        "opendive",
        "mcp-opendive",
        "mcp_opendive",
    }
)
DEFAULT_API_TOOLSETS = ("hermes-api-server", "no_mcp")


def _render_mcp_entry(command: str, args: list[str], indent: int = 2) -> list[str]:
    pad = " " * indent
    sub = " " * (indent + 2)
    env_sub = " " * (indent + 4)
    args_literal = "[" + ", ".join(_yaml_quote(arg) for arg in args) + "]"
    return [
        f"{pad}opendive:\n",
        f"{sub}command: {_yaml_quote(command)}\n",
        f"{sub}args: {args_literal}\n",
        f"{sub}env:\n",
        f'{env_sub}OPENDIVE_MCP_SOURCE: "hermes_cli"\n',
        f"{sub}enabled: true\n",
    ]


def _upsert_mapping_child(
    lines: list[str],
    parent_key: str,
    child_key: str,
    child_lines: list[str],
    *,
    start: int = 0,
    end: int | None = None,
    parent_indent: int = 0,
) -> list[str]:
    """Insert or replace ``parent_key.child_key`` in-place while preserving comments."""
    out = list(lines)
    limit = len(out) if end is None else end
    parent_idx = _find_key_line(out, parent_key, start, limit, parent_indent)
    if parent_idx is None:
        if out and out[-1].strip():
            out.append("\n")
        if out and not out[-1].endswith("\n"):
            out[-1] = out[-1] + "\n"
        out.append(f"{' ' * parent_indent}{parent_key}:\n")
        out.extend(child_lines)
        return out

    after_colon = out[parent_idx].split(":", 1)[1].strip()
    if after_colon in ("{}", "{ }"):
        out[parent_idx] = f"{' ' * parent_indent}{parent_key}:\n"
        out[parent_idx + 1 : parent_idx + 1] = child_lines
        return out

    p_end = _block_end(out, parent_idx, limit, parent_indent)
    child_indent = parent_indent + 2
    child_idx = _find_key_line(out, child_key, parent_idx + 1, p_end, child_indent)
    if child_idx is not None:
        c_end = _block_end(out, child_idx, p_end, child_indent)
        out[child_idx:c_end] = child_lines
    else:
        out[p_end:p_end] = child_lines
    return out


def _upsert_scalar_in_block(
    lines: list[str],
    start: int,
    end: int,
    indent: int,
    key: str,
    rendered_value: str,
) -> list[str]:
    out = list(lines)
    key_idx = _find_key_line(out, key, start, end, indent)
    new_line = f"{' ' * indent}{key}: {rendered_value}\n"
    if key_idx is not None:
        out[key_idx] = new_line
    else:
        out.insert(end, new_line)
    return out


def _upsert_api_server(lines: list[str], host: str, port: int) -> list[str]:
    """Ensure ``gateway.api_server`` sets enabled/host/port without touching key/extras."""
    out = list(lines)
    gw_idx = _find_key_line(out, "gateway", 0, len(out), 0)
    if gw_idx is None:
        if out and out[-1].strip():
            out.append("\n")
        if out and not out[-1].endswith("\n"):
            out[-1] = out[-1] + "\n"
        out.extend(
            [
                "gateway:\n",
                "  api_server:\n",
                "    enabled: true\n",
                f"    host: {_yaml_quote(host)}\n",
                f"    port: {port}\n",
            ]
        )
        return out

    gw_after = out[gw_idx].split(":", 1)[1].strip()
    if gw_after in ("{}", "{ }"):
        out[gw_idx] = "gateway:\n"
    gw_end = _block_end(out, gw_idx, len(out), 0)
    api_idx = _find_key_line(out, "api_server", gw_idx + 1, gw_end, 2)
    if api_idx is None:
        out[gw_end:gw_end] = [
            "  api_server:\n",
            "    enabled: true\n",
            f"    host: {_yaml_quote(host)}\n",
            f"    port: {port}\n",
        ]
        return out

    api_after = out[api_idx].split(":", 1)[1].strip()
    if api_after in ("{}", "{ }"):
        out[api_idx] = "  api_server:\n"
    for key, val in (
        ("enabled", "true"),
        ("host", _yaml_quote(host)),
        ("port", str(port)),
    ):
        gw_end = _block_end(out, gw_idx, len(out), 0)
        api_end = _block_end(out, api_idx, gw_end, 2)
        out = _upsert_scalar_in_block(out, api_idx + 1, api_end, 4, key, val)
    return out


def _render_list_entry(key: str, items: list[str], indent: int = 2) -> list[str]:
    pad = " " * indent
    item_pad = " " * (indent + 2)
    return [f"{pad}{key}:\n", *(f"{item_pad}- {item}\n" for item in items)]


def _desired_api_toolsets(existing_parsed: dict[str, Any]) -> list[str]:
    """Return a safe platform_toolsets.api_server list without computer_use or MCP."""
    pt = existing_parsed.get("platform_toolsets")
    raw = pt.get("api_server") if isinstance(pt, dict) else None
    if not isinstance(raw, list):
        return list(DEFAULT_API_TOOLSETS)
    cleaned = [
        str(item)
        for item in raw
        if str(item).strip()
        and str(item).strip().lower().replace("-", "_")
        not in {x.replace("-", "_") for x in UNSAFE_API_TOOLSETS}
    ]
    if not cleaned:
        cleaned = ["hermes-api-server"]
    if "no_mcp" not in cleaned:
        cleaned.append("no_mcp")
    return cleaned


def _api_toolsets_isolated(toolsets: Any) -> bool:
    if not isinstance(toolsets, list):
        return False
    norm = {str(x).strip().lower().replace("-", "_") for x in toolsets}
    unsafe_norm = {x.replace("-", "_") for x in UNSAFE_API_TOOLSETS}
    return "no_mcp" in norm and not (norm & unsafe_norm)


def compute_updated_config(
    original_text: str,
    *,
    command: str,
    args: list[str],
    api_host: str | None = "127.0.0.1",
    api_port: int | None = 8642,
    isolate_api_toolsets: bool = True,
) -> str:
    """Return updated config.yaml text preserving unrelated lines and comments."""
    if original_text and not original_text.endswith("\n"):
        original_text += "\n"
    lines = original_text.splitlines(keepends=True) if original_text else []
    updated = _upsert_mapping_child(
        lines,
        "mcp_servers",
        "opendive",
        _render_mcp_entry(command, args, indent=2),
    )
    if api_host is not None and api_port is not None:
        updated = _upsert_api_server(updated, api_host, api_port)
        if isolate_api_toolsets:
            parsed = validate_yaml(original_text) if original_text.strip() else {}
            safe_list = _desired_api_toolsets(parsed)
            updated = _upsert_mapping_child(
                updated,
                "platform_toolsets",
                "api_server",
                _render_list_entry("api_server", safe_list, indent=2),
            )
    text = "".join(updated)
    if text and not text.endswith("\n"):
        text += "\n"
    return text


def validate_yaml(text: str) -> dict[str, Any]:
    if yaml is None:
        raise RuntimeError("PyYAML is required to validate config.yaml.")
    parsed = yaml.safe_load(text)
    if parsed is None:
        return {}
    if not isinstance(parsed, dict):
        raise TypeError("config.yaml root must be a YAML mapping.")
    return parsed


def redact_diff_line(line: str) -> str:
    """Redact secret-like key/value lines in printed unified diffs."""
    if not line or line.startswith(("---", "+++", "@@")):
        return line
    prefix, body = line[0], line[1:]
    match = SECRET_KEY_RE.match(body)
    if not match:
        return line
    value = match.group(2).strip()
    if value.startswith("${") and value.endswith("}"):
        return line
    return f"{prefix}{match.group(1)}<REDACTED>\n"


def render_redacted_diff(old_text: str, new_text: str, config_path: Path) -> str:
    diff_lines = difflib.unified_diff(
        old_text.splitlines(keepends=True),
        new_text.splitlines(keepends=True),
        fromfile=f"a/{config_path.name}",
        tofile=f"b/{config_path.name}",
        n=2,
    )
    return "".join(redact_diff_line(line) for line in diff_lines)


def resolve_default_command(repo_root: Path = REPO_ROOT) -> tuple[str, list[str]]:
    console_script = repo_root / "daemon" / ".venv" / "bin" / "opendive-mcp"
    if console_script.exists() and os.access(console_script, os.X_OK):
        return str(console_script), []
    venv_python = repo_root / "daemon" / ".venv" / "bin" / "python"
    if venv_python.exists() and os.access(venv_python, os.X_OK):
        return str(venv_python), ["-m", "opendive_daemon.mcp_server"]
    return sys.executable, ["-m", "opendive_daemon.mcp_server"]


def parse_loopback_api_url(api_url: str) -> tuple[str, int]:
    parsed = urlparse(api_url)
    if parsed.scheme != "http" or not parsed.hostname:
        raise ValueError(f"Expected http:// loopback API URL, got {api_url!r}.")
    if parsed.hostname not in ("127.0.0.1", "localhost", "::1"):
        raise ValueError(f"Refusing non-loopback Hermes API host {parsed.hostname!r}.")
    return parsed.hostname, parsed.port or 8642


def probe_tcp(host: str, port: int, timeout_s: float = 0.75) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout_s):
            return True
    except OSError:
        return False


def probe_broker_socket(
    socket_path: Path, timeout_s: float = 1.0
) -> tuple[bool, dict[str, Any] | str | None]:
    if not socket_path.exists():
        return False, "socket_missing"
    request = {
        "id": str(uuid4()),
        "method": "desktop_status",
        "params": {},
        "meta": {"source": "mcp", "origin_chain": [], "hop_count": 0},
    }
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout_s)
            sock.connect(str(socket_path))
            sock.sendall((json.dumps(request) + "\n").encode("utf-8"))
            chunks: list[bytes] = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chunks.append(data)
                if b"\n" in data:
                    break
    except OSError as exc:
        return False, exc.strerror or str(exc)
    raw = b"".join(chunks).split(b"\n", 1)[0]
    if not raw:
        return False, "empty_response"
    try:
        response = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return False, "invalid_json"
    if isinstance(response, dict) and response.get("ok") is True:
        return True, response.get("result")
    err = response.get("error") if isinstance(response, dict) else None
    if isinstance(err, dict):
        return False, str(err.get("code") or err.get("message") or "error")
    return False, "error"


def build_status(
    *, config_path: Path, api_url: str, socket_path: Path
) -> dict[str, Any]:
    host, port = parse_loopback_api_url(api_url)
    config_exists = config_path.exists()
    mcp_configured = False
    mcp_enabled: bool | None = None
    mcp_command: str | None = None
    api_cfg_enabled: bool | None = None
    api_toolsets: list[str] | None = None
    api_isolated = False

    if config_exists:
        parsed = validate_yaml(config_path.read_text(encoding="utf-8"))
        mcp_servers = parsed.get("mcp_servers")
        if isinstance(mcp_servers, dict) and isinstance(
            mcp_servers.get("opendive"), dict
        ):
            entry = mcp_servers["opendive"]
            mcp_configured = True
            mcp_enabled = bool(entry.get("enabled", True))
            cmd = entry.get("command")
            mcp_command = str(cmd) if cmd is not None else None
        gateway = parsed.get("gateway")
        if isinstance(gateway, dict) and isinstance(gateway.get("api_server"), dict):
            api_cfg_enabled = bool(gateway["api_server"].get("enabled", False))
        elif isinstance(gateway, dict) and isinstance(gateway.get("platforms"), dict):
            plat_api = gateway["platforms"].get("api_server")
            if isinstance(plat_api, dict):
                api_cfg_enabled = bool(plat_api.get("enabled", False))
        pt = parsed.get("platform_toolsets")
        if isinstance(pt, dict) and isinstance(pt.get("api_server"), list):
            api_toolsets = [str(item) for item in pt["api_server"]]
            api_isolated = _api_toolsets_isolated(api_toolsets)

    socket_exists = socket_path.exists()
    socket_mode: str | None = None
    if socket_exists:
        socket_mode = oct(stat.S_IMODE(socket_path.stat().st_mode))
    broker_ok, broker_info = probe_broker_socket(socket_path)
    api_listening = probe_tcp(host, port)
    note = (
        "Next step: add a random >=16-char API_SERVER_KEY to ~/.hermes/.env "
        "(e.g. `openssl rand -hex 32`), then run `hermes gateway restart`."
        if not api_listening
        else (
            "API_SERVER_KEY is required by Hermes gateway and is never read or "
            "modified by this script."
        )
    )
    return {
        "config_path": str(config_path),
        "config_exists": config_exists,
        "opendive_mcp_configured": mcp_configured,
        "opendive_mcp_enabled": mcp_enabled,
        "opendive_mcp_command": mcp_command,
        "api_server_config_enabled": api_cfg_enabled,
        "api_server_toolsets": api_toolsets,
        "api_server_isolated": api_isolated,
        "api_server_host": host,
        "api_server_port": port,
        "api_server_listening": api_listening,
        "broker_socket_path": str(socket_path),
        "broker_socket_exists": socket_exists,
        "broker_socket_mode": socket_mode,
        "broker_status_ok": broker_ok,
        "broker_status": broker_info,
        "note": note,
    }


def _backup_path(config_path: Path) -> Path:
    stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
    return config_path.with_name(f"{config_path.name}.bak-opendive-{stamp}")


def apply_config(
    *,
    config_path: Path,
    command: str,
    args: list[str],
    api_host: str | None,
    api_port: int | None,
    isolate_api_toolsets: bool = True,
) -> tuple[bool, Path | None, str]:
    old_text = config_path.read_text(encoding="utf-8") if config_path.exists() else ""
    new_text = compute_updated_config(
        old_text,
        command=command,
        args=args,
        api_host=api_host,
        api_port=api_port,
        isolate_api_toolsets=isolate_api_toolsets,
    )
    parsed = validate_yaml(new_text)
    if (
        not isinstance(parsed.get("mcp_servers"), dict)
        or "opendive" not in parsed["mcp_servers"]
    ):
        raise ValueError(
            "Updated YAML verification failed: missing mcp_servers.opendive"
        )

    diff = render_redacted_diff(old_text, new_text, config_path)
    if old_text == new_text:
        return False, None, diff

    backup: Path | None = None
    if config_path.exists():
        backup = _backup_path(config_path)
        backup.write_text(old_text, encoding="utf-8")
        os.chmod(backup, 0o600)

    config_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = config_path.with_name(f".{config_path.name}.opendive.tmp")
    tmp_path.write_text(new_text, encoding="utf-8")
    os.chmod(tmp_path, 0o600)
    tmp_path.replace(config_path)
    # Re-read and verify round-trip cleanly.
    validate_yaml(config_path.read_text(encoding="utf-8"))
    return True, backup, diff


def _print_status(status: dict[str, Any], as_json: bool) -> None:
    if as_json:
        print(json.dumps(status, indent=2, sort_keys=True))
        return
    print(f"Hermes config: {status['config_path']} (exists={status['config_exists']})")
    print(
        "  mcp_servers.opendive: "
        f"configured={status['opendive_mcp_configured']} "
        f"enabled={status['opendive_mcp_enabled']} "
        f"command={status['opendive_mcp_command']}"
    )
    print(
        f"  gateway.api_server: config_enabled={status['api_server_config_enabled']} "
        f"listening={status['api_server_listening']} "
        f"({status['api_server_host']}:{status['api_server_port']}) "
        f"toolsets_isolated={status['api_server_isolated']} "
        f"toolsets={status['api_server_toolsets']}"
    )
    print(
        f"  OpenDive MCP broker: {status['broker_socket_path']} "
        f"exists={status['broker_socket_exists']} "
        f"mode={status['broker_socket_mode']} "
        f"status_ok={status['broker_status_ok']}"
    )
    print(f"Note: {status['note']}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Inspect or safely configure the local Hermes <-> OpenDive bridge."
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--status", action="store_true", help="Read-only bridge check.")
    mode.add_argument(
        "--dry-run", action="store_true", help="Print proposed redacted YAML diff."
    )
    mode.add_argument(
        "--apply", action="store_true", help="Backup and update config.yaml safely."
    )
    parser.add_argument(
        "--config", type=Path, default=DEFAULT_CONFIG_PATH, help="Hermes config.yaml"
    )
    parser.add_argument(
        "--api-url", default=DEFAULT_API_URL, help="Loopback Hermes Runs API URL."
    )
    parser.add_argument(
        "--socket",
        type=Path,
        default=Path(
            os.environ.get("OPENDIVE_MCP_SOCKET") or str(DEFAULT_SOCKET_PATH)
        ).expanduser(),
        help="OpenDive MCP broker Unix socket path.",
    )
    parser.add_argument("--command", help="Override opendive-mcp executable path.")
    parser.add_argument(
        "--args",
        nargs="*",
        dest="mcp_args",
        help="Override arguments passed to opendive-mcp command.",
    )
    parser.add_argument(
        "--no-api-server",
        action="store_true",
        help="Only configure mcp_servers.opendive; leave gateway.api_server untouched.",
    )
    parser.add_argument(
        "--no-toolset-isolation",
        action="store_true",
        help="Do not update platform_toolsets.api_server.",
    )
    parser.add_argument(
        "--json", action="store_true", help="Emit JSON output for --status."
    )
    args = parser.parse_args(argv)

    config_path = args.config.expanduser()
    socket_path = args.socket.expanduser()
    host, port = parse_loopback_api_url(args.api_url)

    if args.status:
        status = build_status(
            config_path=config_path, api_url=args.api_url, socket_path=socket_path
        )
        _print_status(status, as_json=args.json)
        return 0

    default_cmd, default_args = resolve_default_command()
    command = args.command or default_cmd
    mcp_args = default_args if args.mcp_args is None else list(args.mcp_args)
    api_host = None if args.no_api_server else host
    api_port = None if args.no_api_server else port
    isolate = not args.no_toolset_isolation

    if args.dry_run:
        old_text = (
            config_path.read_text(encoding="utf-8") if config_path.exists() else ""
        )
        new_text = compute_updated_config(
            old_text,
            command=command,
            args=mcp_args,
            api_host=api_host,
            api_port=api_port,
            isolate_api_toolsets=isolate,
        )
        validate_yaml(new_text)
        diff = render_redacted_diff(old_text, new_text, config_path)
        if not diff:
            print("No changes needed (config.yaml already up to date).")
        else:
            print(f"Planned backup: {_backup_path(config_path)} (mode 0600)")
            print("Proposed diff (no files modified):")
            print(diff, end="" if diff.endswith("\n") else "\n")
            if api_host is not None and not probe_tcp(api_host, api_port or 8642):
                print(
                    "Next step: add a random >=16-char API_SERVER_KEY to "
                    "~/.hermes/.env (e.g. `openssl rand -hex 32`), then run "
                    "`hermes gateway restart`."
                )
        return 0

    changed, backup, diff = apply_config(
        config_path=config_path,
        command=command,
        args=mcp_args,
        api_host=api_host,
        api_port=api_port,
        isolate_api_toolsets=isolate,
    )
    if not changed:
        print("No changes needed (config.yaml already up to date).")
    else:
        if backup is not None:
            print(f"Backup created: {backup} (mode 0600)")
        print(f"Updated: {config_path} (mode 0600)")
        print(diff, end="" if diff.endswith("\n") else "\n")
        print(
            "Note: API_SERVER_KEY was not read or modified. Ensure it is set in "
            "~/.hermes/.env before starting `hermes gateway`."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
