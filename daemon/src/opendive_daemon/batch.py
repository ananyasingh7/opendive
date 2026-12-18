"""Incremental decoding and per-call accounting for streamed action arrays."""

import json
from dataclasses import dataclass, field


class DuplicateField(ValueError):
    """One JSON object repeated a key, typically several actions merged into one object."""


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        seen, repeated = set(), []
        for key, _ in pairs:
            if key in seen and key not in repeated:
                repeated.append(key)
            seen.add(key)
        raise DuplicateField("Duplicate batch field " + ", ".join(map(repr, repeated)))
    return obj


@dataclass(frozen=True)
class Part:
    id: str
    action: dict
    stop: bool


class Scanner:
    """Consume only the new suffix of a growing call. Never match nested keys."""

    def __init__(self):
        self.offset = 0
        self.quoted = self.escaped = self.comma = False
        self.depth = self.count = 0
        self.stop = True
        self.phase = "prefix"

    def scan(self, key, data):
        while self.offset < len(data) and self.phase != "end":
            i = self.offset
            self.offset += 1
            c = data[i]
            if self.quoted:
                if self.escaped:
                    self.escaped = False
                elif c == "\\":
                    self.escaped = True
                elif c == '"':
                    self.quoted = False
                continue
            if self.phase == "prefix":
                if c == '"':
                    self.quoted = True
                elif c == "[":
                    # Complete the prefix with an empty array. Only optional
                    # scalar metadata may precede a top-level actions field.
                    obj = json.loads(data[:i] + "[]}", object_pairs_hook=unique_object)
                    self.stop = obj.get("stop_on_ui_change", True)
                    if (
                        obj.get("actions") != []
                        or type(self.stop) is not bool
                        or obj.keys() - {"actions", "stop_on_ui_change", "risk_level"}
                        or obj.get("risk_level", "low") not in ("low", "medium", "high")
                    ):
                        raise ValueError("Invalid batch prefix")
                    self.phase = "items"
                continue
            if not self.depth:
                if c in " \n\t\r":
                    continue
                if c == "]" and self.comma:
                    self.phase = "end"
                    return
                if self.comma and c == ",":
                    self.comma = False
                    continue
                if self.comma or c != "{" or self.count >= 8:
                    raise ValueError("Invalid batch item")
                self.start = i
            if c == '"':
                self.quoted = True
            elif c in "{[":
                self.depth += 1
            elif c in "}]":
                self.depth -= 1
                if not self.depth:
                    action = json.loads(
                        data[self.start : i + 1], object_pairs_hook=unique_object
                    )
                    self.count += 1
                    self.comma = True
                    yield Part(key, action, self.stop)


@dataclass
class Dispatch:
    """One logical model call, distinct correlated IPC batches for each step."""

    id: str
    actions: list = field(default_factory=list)
    results: list = field(default_factory=list)
    error: str | None = None

    def record(self, result):
        if not result.startswith("{"):
            self.error = result
            return
        ack = json.loads(result)
        self.results.append(ack)
        if ack["status"] != "ok" or ack["error"] or ack["completed_count"] != 1:
            self.error = ack["error"] or f"Action stopped ({ack['status']})"

    def summary(self):
        return json.dumps(
            {
                "status": "error" if self.error else "ok",
                "completed_count": sum(r["completed_count"] for r in self.results),
                "error": self.error,
                "results": self.results,
            },
            separators=(",", ":"),
        )
