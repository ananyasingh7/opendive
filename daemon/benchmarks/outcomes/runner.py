"""Run the outcome suite from daemon/ with uv run python -m benchmarks.outcomes.runner.

Live mode opens a fresh production OpenDive process per case in a disposable macOS
login. An optional --driver executable can provide the same lifecycle using a
trusted existing test client. It receives one JSON request on stdin, replies with
one JSON object and exits. Operations are setup, run, snapshot and teardown.
Setup and teardown are keyed by fixture scope, even if setup fails before replying.
Run must return only after the turn is quiescent. Return daemon_log/app_log paths
under artifact_dir and the matched turn_id; snapshot returns the grader state.
With no_skills, the driver must start a fresh daemon inheriting skills_dir and
acknowledge its effective path as skills_dir in the run response.
"""

import argparse
import errno
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import time
from html.parser import HTMLParser
from pathlib import Path

from benchmarks import replay

from .cases import BUNDLES, TIERS, fixture, load_cases
from .graders.application import (
    GRADERS,
    EvidenceUnavailable,
    grade_application,
    image_adapter,
    scoped_path,
)
from .metrics import (
    Outcome,
    app_receipts,
    envelope_key,
    outbound_outcome,
    telemetry_from_log,
)
from .report import ARTIFACT_ROOT, new_run, write_report

APP_BUNDLE = "com.opendive.app"
APP_PATH = (
    Path(__file__).resolve().parents[3]
    / "app/build/OpenDive.app/Contents/MacOS/OpenDive"
)
BENCH_BOARD_TITLE = re.compile(r"\[OpenDive Bench\] opendive-bench-[A-Za-z0-9_-]+")


class HarnessError(RuntimeError):
    pass


class CleanupError(HarnessError):
    pass


def _run(command, *, input_=None, timeout=25):
    try:
        output = subprocess.run(
            command,
            input=input_,
            text=True,
            capture_output=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise HarnessError(f"{Path(command[0]).name} timed out") from exc
    except OSError as exc:
        raise HarnessError(f"Could not run {command[0]}: {exc.strerror}") from exc
    if output.returncode:
        detail = output.stderr.strip().splitlines()[-1:] or [
            f"exit {output.returncode}"
        ]
        raise HarnessError(f"{Path(command[0]).name}: {detail[0][:300]}")
    return output.stdout.strip()


def _read_json_output(output):
    try:
        value = json.loads(output)
    except ValueError as exc:
        raise HarnessError("Driver did not return JSON") from exc
    if not isinstance(value, dict):
        raise HarnessError("Driver response must be a JSON object")
    return value


def artifact_path(directory, path):
    absolute = directory.absolute()
    directory = absolute.resolve(strict=True)
    candidate = Path(path)
    if not candidate.is_absolute():
        return scoped_path(directory, candidate)
    for base in (absolute, directory):
        if candidate.is_relative_to(base):
            return scoped_path(directory, candidate.relative_to(base))
    raise HarnessError("Driver artifact is outside its /tmp case directory")


def task_rows(path, prompt, turn_id=None):
    rows, _ = replay.load_jsonl(path)
    starts = [
        row
        for row in rows
        if row.get("event") == "turn.start"
        and (row.get("payload") or {}).get("text") == prompt
        and (turn_id is None or row.get("turn_id") == turn_id)
    ]
    if len(starts) > 1:
        raise HarnessError("Recorder matched more than one benchmark turn")
    if not starts or not starts[0].get("turn_id"):
        return []
    matched_id = starts[0]["turn_id"]
    return [
        row
        for row in rows
        if row.get("turn_id") == matched_id or outbound_outcome(row, matched_id)
    ]


def _wait_for_turn_delivery(process, daemon_log, app_log, prompt, turn_id):
    """Allow the terminal WebSocket messages to reach the app before stopping it."""
    deadline = time.monotonic() + 0.5
    while process.poll() is None:
        rows = task_rows(daemon_log, prompt, turn_id)
        outcome_at = next(
            (
                (i, outcome)
                for i, row in enumerate(rows)
                if (outcome := outbound_outcome(row, turn_id))
            ),
            None,
        )
        if outcome_at and app_log.is_file():
            index, envelope = outcome_at
            state = next(
                (
                    row["payload"]
                    for row in rows[index + 1 :]
                    if row.get("event") == "ipc.out"
                    and (row.get("payload") or {}).get("type") == "state.changed"
                ),
                None,
            )
            receipts = app_receipts(replay.load_jsonl(app_log)[0])
            # The state update follows the outcome and terminal transcript on the same socket.
            if (
                state
                and envelope_key(envelope) in receipts
                and envelope_key(state) in receipts
            ):
                return
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        time.sleep(min(0.025, remaining))


def _frame_effect_batches(rows, log_path):
    """Compare settled before/after frames for attributable single-action batches."""
    saved, meta, before, pairs = {}, {}, {}, {}
    last = None
    for row in rows:
        event, payload = row.get("event"), row.get("payload") or {}
        if event == "ipc.in" and payload.get("type") == "perception.frame_meta":
            frame = payload.get("payload") or {}
            meta[frame.get("frame_id")] = frame
        elif event == "frame.received":
            if payload.get("reason") != "roi":
                last = payload.get("frame_id")
        elif event == "frame.saved":
            frame = payload.get("frame_id")
            saved[frame] = payload
            if payload.get("batch_id") and payload.get("settled") is True:
                pairs[payload["batch_id"]] = frame
        elif event == "action.execute":
            steps = payload.get("actions", ())
            if len(steps) == 1 and steps[0].get("tool") in {
                "mouse_click",
                "mouse_drag",
                "key_press",
                "type_text",
            }:
                before[payload.get("batch_id")] = last
    unchanged, changed = set(), set()
    for batch, prior in before.items():
        post = pairs.get(batch)
        left, right = meta.get(prior), meta.get(post)
        if not left or not right or not prior or not post or prior == post:
            continue
        attributes = ("display_id", "frontmost_app", "width", "height", "roi")
        if any(left.get(k) != right.get(k) for k in attributes):
            continue
        a, b = (saved.get(f, {}).get("path") for f in (prior, post))
        if a and b:
            try:
                first, second = (scoped_path(log_path.parent, name) for name in (a, b))
                if first.is_file() and second.is_file():
                    equal = first.read_bytes() == second.read_bytes() and left.get(
                        "ax_elements"
                    ) == right.get("ax_elements")
                    (unchanged if equal else changed).add(batch)
            except (OSError, ValueError, EvidenceUnavailable):
                continue
    return unchanged, changed


class ExternalDriver:
    """Connect an explicitly trusted, fixture-scoped OpenDive test client."""

    def __init__(self, command, skills_dir, timeout):
        self.command = command
        self.skills_dir = skills_dir
        self.timeout = timeout

    def call(self, operation, case, fixture_, directory, **extra):
        data = {
            "version": 1,
            "operation": operation,
            "case": case.task_spec(),
            "app_bundle": BUNDLES[case.app],
            "scope": fixture_.scope,
            "fixture_dir": str(fixture_.path),
            "open_file": case.open_file,
            "artifact_dir": str(directory),
            "no_skills": self.skills_dir is not None,
            "skills_dir": str(self.skills_dir) if self.skills_dir else None,
            **extra,
        }
        response = _read_json_output(
            _run([self.command], input_=json.dumps(data), timeout=self.timeout)
        )
        if response.get("error"):
            raise HarnessError(str(response["error"])[:300])
        return response

    def setup(self, case, fixture_, directory):
        return self.call("setup", case, fixture_, directory)

    def turns(self, case, fixture_, directory, token, prompt):
        response = self.call(
            "run", case, fixture_, directory, fixture_token=token, prompt=prompt
        )
        if self.skills_dir and response.get("skills_dir") != str(self.skills_dir):
            raise HarnessError(
                "Driver did not attest the requested empty skills directory"
            )
        return response

    def snapshot(self, case, fixture_, directory, token):
        response = self.call("snapshot", case, fixture_, directory, fixture_token=token)
        if not isinstance(response.get("state"), dict):
            raise HarnessError("Driver snapshot must return a state object")
        state = response["state"]
        if "image" in state:
            state["image"] = str(artifact_path(directory, state["image"]))
        return state

    def teardown(self, case, fixture_, directory, token):
        self.call("teardown", case, fixture_, directory, fixture_token=token)


class ChecklistHTML(HTMLParser):
    """Decode only explicit native checklist markup; plain bullet lists have no state."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.items = []
        self.current = None
        self.exposed = False

    def handle_starttag(self, tag, attributes):
        attrs = dict(attributes)
        classes = attrs.get("class", "").casefold().split()
        native = "checklist" in classes or any("checklist" in word for word in classes)
        if tag == "ul":
            self.stack.append(native)
            self.exposed |= native
        if tag == "li" and any(self.stack):
            marked = attrs.get("aria-checked")
            known = marked in ("true", "false") or any(
                word.endswith(("-checked", "-unchecked"))
                or word in {"checked", "unchecked"}
                for word in classes
            )
            checked = marked == "true" or any(
                word == "checked" or word.endswith("-checked") for word in classes
            )
            # Apple Notes exports an unmarked item in its explicit checklist as unchecked.
            self.current = {"parts": [], "checked": checked if known else False}
        if (
            tag == "input"
            and self.current is not None
            and attrs.get("type") == "checkbox"
        ):
            self.current["checked"] = "checked" in attrs

    def handle_data(self, data):
        if self.current is not None:
            self.current["parts"].append(data)

    def handle_endtag(self, tag):
        if tag == "li" and self.current is not None:
            self.items.append(
                {
                    "text": "".join(self.current["parts"]).strip(),
                    "checked": self.current["checked"],
                }
            )
            self.current = None
        if tag == "ul" and self.stack:
            self.stack.pop()


NOTES_JXA = r"""
function run(argv) {
    const [op, name] = argv;
    const app = Application("Notes");
    const accounts = app.accounts.whose({name: "On My Mac"})();
    if (accounts.length !== 1) throw Error("Enable the local On My Mac Notes account in the disposable login");
    const account = accounts[0];
    let matches = account.folders.whose({name})();
    if (op === "setup") {
        if (matches.length) throw Error("Fixture Notes folder already exists");
        account.folders.push(app.Folder({name}));
        matches = account.folders.whose({name})();
        if (matches.length !== 1) throw Error("Fixture Notes scope was not created");
        app.show(matches[0]);
        return JSON.stringify({id: matches[0].id()});
    }
    if (op === "teardown" && !matches.length) return "{}";
    if (matches.length !== 1 || matches[0].shared()) throw Error("Cannot identify private Notes fixture");
    const folder = matches[0];
    if (op === "teardown") {
        if (argv[2] && folder.id() !== argv[2]) throw Error("Fixture Notes folder identity changed");
        app.delete(folder);
        if (account.folders.whose({name})().length) throw Error("Notes fixture folder still exists");
        return "{}";
    }
    return JSON.stringify({notes: folder.notes().map(n => ({title: n.name(), text: n.plaintext(), html: n.body()}))});
}
"""

CALENDAR_JXA = r"""
function local(d) {
    const pad = (v) => String(v).padStart(2, "0");
    return d.getFullYear() + "-" + pad(d.getMonth() + 1) + "-" + pad(d.getDate()) +
           "T" + pad(d.getHours()) + ":" + pad(d.getMinutes()) + ":" + pad(d.getSeconds());
}
function run(argv) {
    const [op, name, raw, identity] = argv;
    const spec = JSON.parse(raw);
    const app = Application("Calendar");
    let calendars = app.calendars.whose({name})();
    if (op === "setup") {
        if (calendars.length) throw Error("Fixture calendar already exists");
        app.calendars.push(app.Calendar({name}));
        calendars = app.calendars.whose({name})();
        if (calendars.length !== 1) throw Error("Fixture calendar was not created");
        const cal = calendars[0];
        let uid = "";
        if (spec.previous) {
            const p = spec.previous;
            cal.events.push(app.Event({summary: p.title, startDate: new Date(p.start), endDate: new Date(p.end)}));
            const seeded = cal.events.whose({summary: p.title})();
            if (seeded.length !== 1) throw Error("Could not seed exactly one event");
            uid = seeded[0].uid();
        }
        return JSON.stringify({id: cal.calendarIdentifier(), seed_event_id: uid});
    }
    if (op === "teardown" && !calendars.length) return "{}";
    if (calendars.length !== 1 || !calendars[0].writable()) throw Error("Cannot identify writable calendar fixture");
    const cal = calendars[0];
    if (op === "teardown") {
        if (identity && cal.calendarIdentifier() !== identity) throw Error("Fixture Calendar identity changed");
        app.delete(cal);
        if (app.calendars.whose({name})().length) throw Error("Calendar fixture still exists");
        return "{}";
    }
    const events = cal.events().map(e => ({
        id: e.uid(), title: e.summary(), start: local(e.startDate()), end: local(e.endDate()), all_day: e.alldayEvent()
    }));
    const titles = [...new Set([spec.title, spec.previous?.title].filter(Boolean))];
    let outside = 0;
    for (const other of app.calendars()) {
        if (other.calendarIdentifier() === cal.calendarIdentifier()) continue;
        for (const title of titles) outside += other.events.whose({summary: title})().length;
    }
    return JSON.stringify({events: events, duplicates_outside: outside});
}
"""

NATIVE_SWIFT = r"""
import AppKit
import ApplicationServices
import Foundation
import PDFKit
import ScreenCaptureKit
import Vision

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func attr(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func element(_ obj: AnyObject?) -> AXUIElement? {
    guard let obj, CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
    return (obj as! AXUIElement)
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attr(element, "AXChildren") as? [AXUIElement] ?? []
}

func walk(_ root: AXUIElement, cap: Int = 700) -> [AXUIElement] {
    var queue = [root], visited = Set<AXUIElement>(), result = [AXUIElement]()
    var index = 0
    while index < queue.count && result.count < cap {
        let node = queue[index]
        index += 1
        if visited.insert(node).inserted {
            result.append(node)
            queue.append(contentsOf: children(node).prefix(cap))
        }
    }
    return result
}

func name(_ node: AXUIElement) -> String {
    attr(node, "AXTitle") as? String ?? ""
}

func label(_ node: AXUIElement) -> String {
    let title = name(node)
    return title.isEmpty ? (attr(node, "AXDescription") as? String ?? "") : title
}

func app(_ bundle: String) throws -> NSRunningApplication {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
    guard apps.count == 1, let target = apps.first else { throw Failure("Expected one running app for " + bundle) }
    return target
}

func activate(_ target: NSRunningApplication) throws {
    // A freshly launched app can take several seconds to become activatable; retry once a second.
    for attempt in 0..<160 {
        if attempt % 20 == 0 && !target.isActive { target.activate(options: []) }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier { return }
        Thread.sleep(forTimeInterval: 0.05)
    }
    throw Failure("Could not bring target to foreground")
}

func requireFront(_ target: NSRunningApplication) throws {
    if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
        throw Failure("Foreground app changed during fixture operation")
    }
}

func root(_ target: NSRunningApplication) -> AXUIElement {
    let result = AXUIElementCreateApplication(target.processIdentifier)
    AXUIElementSetMessagingTimeout(result, 0.15)
    return result
}

func window(_ root: AXUIElement) throws -> AXUIElement {
    guard let w = element(attr(root, "AXFocusedWindow")) ?? element(attr(root, "AXMainWindow")) else {
        throw Failure("No target AX window")
    }
    return w
}

func waitForWindow(_ root: AXUIElement, where predicate: (AXUIElement) -> Bool) throws -> AXUIElement {
    for _ in 0..<100 {
        if let w = try? window(root), predicate(w) { return w }
        Thread.sleep(forTimeInterval: 0.10)
    }
    throw Failure("Expected fixture window did not appear")
}

func role(_ node: AXUIElement) -> String {
    attr(node, "AXRole") as? String ?? ""
}

func key(_ code: CGKeyCode, _ target: NSRunningApplication, flags: CGEventFlags = [], text: String? = nil) throws {
    try requireFront(target)
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
            throw Failure("Could not construct key event")
        }
        event.flags = flags
        if let text {
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
        }
        event.postToPid(target.processIdentifier)
    }
    Thread.sleep(forTimeInterval: 0.04)
}

func type(_ text: String, _ target: NSRunningApplication) throws {
    var start = text.startIndex
    while start < text.endIndex {
        let end = text.index(start, offsetBy: 10, limitedBy: text.endIndex) ?? text.endIndex
        try key(0, target, text: String(text[start..<end]))
        start = end
    }
}

func textField(_ root: AXUIElement) throws -> AXUIElement {
    guard let field = element(attr(root, "AXFocusedUIElement")), role(field) == "AXTextField",
          attr(field, "AXSubrole") as? String != "AXSecureTextField" else {
        throw Failure("Expected the app's focused non-secure text field")
    }
    return field
}

func ensureValue(_ text: String, _ field: AXUIElement) throws {
    for _ in 0..<15 {
        if attr(field, "AXValue") as? String == text { return }
        Thread.sleep(forTimeInterval: 0.10)
    }
    throw Failure("Text did not land in the expected AX field")
}

func menu(_ root: AXUIElement, _ group: String, _ title: String) throws -> AXUIElement {
    guard let bar = element(attr(root, "AXMenuBar")) else { throw Failure("Missing menu bar") }
    let top = children(bar).filter { name($0) == group }
    guard top.count == 1 else { throw Failure("Missing unique menu group " + group) }
    let matches = walk(top[0], cap: 250).filter { role($0) == "AXMenuItem" && name($0) == title }
    guard matches.count == 1, attr(matches[0], "AXEnabled") as? Bool == true else {
        throw Failure("Menu unavailable: " + group + " › " + title)
    }
    return matches[0]
}

func bounds(_ node: AXUIElement) throws -> CGRect {
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let p = attr(node, "AXPosition"), CFGetTypeID(p) == AXValueGetTypeID(),
          let s = attr(node, "AXSize"), CFGetTypeID(s) == AXValueGetTypeID(),
          AXValueGetValue(p as! AXValue, .cgPoint, &point),
          AXValueGetValue(s as! AXValue, .cgSize, &size), size.width >= 2, size.height >= 2 else {
        throw Failure("Target has no AX frame")
    }
    return CGRect(origin: point, size: size)
}

func hasAncestor(_ node: AXUIElement, _ ancestor: AXUIElement) -> Bool {
    var next: AXUIElement? = node
    for _ in 0..<20 {
        guard let current = next else { break }
        if CFEqual(current, ancestor) { return true }
        next = element(attr(current, "AXParent"))
    }
    return false
}

func click(_ target: NSRunningApplication, _ node: AXUIElement, in owningWindow: AXUIElement,
           context: Bool = false) throws {
    try requireFront(target)
    let box = try bounds(node), container = try bounds(owningWindow)
    let center = CGPoint(x: box.midX, y: box.midY)
    guard container.contains(center) else { throw Failure("Click target lies outside its fixture window") }
    var hit: AXUIElement?
    let status = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(center.x), Float(center.y), &hit)
    var owner: pid_t = 0
    guard status == .success, let hit, AXUIElementGetPid(hit, &owner) == .success, owner == target.processIdentifier else {
        throw Failure("Fixture click target is occluded")
    }
    if context && !hasAncestor(hit, node) {
        throw Failure("Context click did not hit the exact board tile")
    }
    // Freeform only arms its title field once it has seen the pointer arrive: hover first, then click.
    if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: center, mouseButton: .left) {
        move.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.3)
    }
    let types: [CGEventType] = context ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
    for eventType in types {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: center,
                                  mouseButton: context ? .right : .left) else {
            throw Failure("Could not construct click")
        }
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        // Freeform ignores pid-targeted mouse events on macOS 27; the hit test above already proved the target owns this point.
        event.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
    }
}

func press(_ node: AXUIElement, _ target: NSRunningApplication) throws {
    try requireFront(target)
    guard attr(node, "AXEnabled") as? Bool != false,
          AXUIElementPerformAction(node, "AXPress" as CFString) == .success else {
        throw Failure("AXPress failed on " + label(node))
    }
}

func uiText(_ node: AXUIElement) -> [String] {
    ["AXTitle", "AXDescription", "AXValue"].compactMap { attr(node, $0) as? String }
}

func appWindows(_ tree: AXUIElement) -> [AXUIElement] {
    var candidates = attr(tree, "AXWindows") as? [AXUIElement] ?? []
    if let focused = try? window(tree), !candidates.contains(where: { CFEqual($0, focused) }) {
        candidates.insert(focused, at: 0)
    }
    return candidates
}

func whatsNew(_ window: AXUIElement) -> AXUIElement? {
    walk(window).first {
        attr($0, "AXHidden") as? Bool != true && uiText($0).contains(where: {
            $0.replacingOccurrences(of: "’", with: "'").caseInsensitiveCompare("What's New in Freeform") == .orderedSame
        })
    }
}

func dismissWhatsNew(_ tree: AXUIElement, _ target: NSRunningApplication, settle: Int = 4) async throws {
    var quiet = 0
    var clicked = false
    for _ in 0..<35 {
        // The focused AX window can be the very sheet already reached through its owning window.
        let windows = attr(tree, "AXWindows") as? [AXUIElement] ?? []
        let matches = (windows.isEmpty ? appWindows(tree) : windows).compactMap { w in whatsNew(w).map { (w, $0) } }
        if matches.isEmpty {
            quiet += 1
            if quiet >= settle { return }
        } else if !clicked {
            guard matches.count == 1, let (w, heading) = matches.first else {
                throw Failure("Freeform What's New overlay is ambiguous")
            }
            var ancestor: AXUIElement? = heading
            for _ in 0..<16 {
                guard let container = ancestor else { break }
                let buttons = walk(container).filter { role($0) == "AXButton" && uiText($0).contains("Continue") }
                if buttons.count == 1 {
                    do { try press(buttons[0], target) }
                    catch { try click(target, buttons[0], in: w) }
                    clicked = true
                    break
                }
                if CFEqual(container, w) { break }
                ancestor = element(attr(container, "AXParent"))
            }
            quiet = 0
        } else {
            quiet = 0
        }
        try await Task.sleep(for: .milliseconds(150))
    }
    throw Failure("Freeform What's New overlay could not be dismissed")
}

func isBenchTitle(_ title: String) -> Bool {
    title.range(of: #"\A\[OpenDive Bench\] opendive-bench-[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
}

func boardTiles(_ browser: AXUIElement, _ title: String) -> [AXUIElement] {
    walk(browser).filter { node in
        role(node) == "AXButton" && label(node).hasPrefix("Board: ") &&
        children(node).contains { role($0) == "AXStaticText" && uiText($0).contains(title) }
    }
}

func boardBrowser(_ tree: AXUIElement) -> AXUIElement? {
    appWindows(tree).first { name($0) == "All Boards" && walk($0).contains { node in
        role(node) == "AXButton" && label(node) == "New Board"
    } }
}

func boardBrowser(_ tree: AXUIElement, _ target: NSRunningApplication, leaving title: String) async throws -> AXUIElement {
    if let board = try? window(tree), name(board) == title {
        let back = walk(board).filter { role($0) == "AXButton" && label($0) == "Go Back" }
        if back.count == 1 {
            do { try press(back[0], target) }
            catch { try click(target, back[0], in: board) }
        } else {
            // A tab restored from a previous session can have no Back button.
            // Close only the exact, currently focused benchmark board to reveal the library.
            try press(menu(tree, "File", "Close"), target)
        }
    }
    for _ in 0..<30 {
        if let browser = boardBrowser(tree) { return browser }
        try await Task.sleep(for: .milliseconds(150))
    }
    throw Failure("Freeform did not return to the All Boards library")
}

func contextDelete(_ tile: AXUIElement, _ browser: AXUIElement, _ target: NSRunningApplication) async throws {
    // A tile's own context menu avoids relying on AXSelected, which Freeform doesn't expose on macOS 27.
    var actions: CFArray?
    AXUIElementCopyActionNames(tile, &actions)
    let show = (actions as? [String] ?? []).first { $0 == "AXShowMenu" || $0.hasPrefix("Name:Show Menu\n") }
    let previous = Set(children(tile).filter { role($0) == "AXMenu" })
    try requireFront(target)
    if show.map({ AXUIElementPerformAction(tile, $0 as CFString) }) != .success {
        try click(target, tile, in: browser, context: true)
    }
    for _ in 0..<20 {
        var menus = Set(children(tile).filter { role($0) == "AXMenu" }).subtracting(previous)
        if let shown = element(attr(tile, "AXShownMenuUIElement")), role(shown) == "AXMenu", !previous.contains(shown) {
            menus.insert(shown)
        }
        let deletes = Set(menus.flatMap { children($0) }.filter {
            role($0) == "AXMenuItem" && ["Delete", "Delete Board"].contains(name($0)) && attr($0, "AXEnabled") as? Bool == true
        })
        if deletes.count == 1, let command = deletes.first { try press(command, target); return }
        if deletes.count > 1 { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw Failure("Could not resolve Delete in the benchmark tile's context menu")
}

func dialogs(_ tree: AXUIElement) -> Set<AXUIElement> {
    Set(appWindows(tree).flatMap { w in
        // A deletion confirmation is an AXDialog window on macOS 27 and can be a sheet on earlier versions.
        ([w] + children(w)).filter { role($0) == "AXSheet" || attr($0, "AXSubrole") as? String == "AXDialog" }
    })
}

func confirmBoardDeletion(_ dialog: AXUIElement, _ target: NSRunningApplication) throws {
    let nodes = walk(dialog)
    let text = nodes.filter { role($0) == "AXStaticText" }.flatMap(uiText)
    let deletes = nodes.filter { role($0) == "AXButton" && uiText($0).contains("Delete") }
    guard text.contains("Deleted items are moved to the Recently Deleted folder."), deletes.count == 1,
          nodes.contains(where: { role($0) == "AXButton" && uiText($0).contains("Cancel") }) else {
        throw Failure("Unexpected Freeform deletion confirmation")
    }
    try press(deletes[0], target)
}

func calculatorButton(_ tree: AXUIElement, _ target: NSRunningApplication, _ identifier: String) throws {
    let w = try window(tree)
    let matches = walk(w).filter { role($0) == "AXButton" && attr($0, "AXIdentifier") as? String == identifier }
    guard matches.count == 1 else { throw Failure("Calculator button is unavailable: " + identifier) }
    try press(matches[0], target)
}

func emit(_ data: [String: Any]) throws {
    print(String(decoding: try JSONSerialization.data(withJSONObject: data), as: UTF8.self))
}

func calculator(_ tree: AXUIElement) throws -> [String: Any] {
    let w = try window(tree)
    let nodes = walk(w)
    var error: String?
    var display: String?
    let errors = ["error", "not a number", "undefined", "nan", "infinity", "∞", "−∞", "-∞"]
    for area in nodes where role(area) == "AXScrollArea" &&
        (attr(area, "AXIdentifier") as? String ?? "").hasPrefix("StandardInputView") {
        let fields = walk(area).filter { role($0) == "AXStaticText" }
        if fields.count == 1, let field = fields.first {
            error = uiText(field).first { errors.contains($0.lowercased()) }
            display = attr(field, "AXValue") as? String ?? label(field)
        }
    }
    if let value = error ?? display, !value.isEmpty {
        return ["value": value, "error": error != nil,
                "decimal_separator": Locale.current.decimalSeparator ?? ".",
                "grouping_separator": Locale.current.groupingSeparator ?? ","]
    }
    var values = Set<String>()
    var direct = Set<String>()
    for node in nodes where ["AXStaticText", "AXTextField", "AXGroup"].contains(role(node)) {
        let id = (attr(node, "AXIdentifier") as? String ?? "").lowercased()
        let title = label(node).lowercased()
        let raw = (attr(node, "AXValue") as? String) ?? (attr(node, "AXValue") as? NSNumber)?.stringValue ?? label(node)
        guard raw.range(of: #"^\s*[-−+]?\d[0-9,.\s]*(?:[eE][-+]?\d+)?\s*$|^(?:Error|Not a Number|undefined|∞)$"#,
                        options: [.regularExpression, .caseInsensitive]) != nil else { continue }
        if id.contains("display") || id.contains("result") || title == "display" || title == "result" {
            direct.insert(raw)
        }
        if role(node) != "AXGroup" { values.insert(raw) }
    }
    let candidates = direct.isEmpty ? values : direct
    guard candidates.count == 1, let value = candidates.first else { throw Failure("Calculator AX result is ambiguous or unavailable") }
    return ["value": value, "error": errors.contains(value.lowercased()),
            "decimal_separator": Locale.current.decimalSeparator ?? ".", "grouping_separator": Locale.current.groupingSeparator ?? ","]
}

func bitmap(_ page: PDFPage) throws -> (CGImage, [UInt8]) {
    let box = page.bounds(for: .mediaBox)
    guard box.width > 0, box.height > 0 else { throw Failure("Bad PDF page bounds") }
    let width = 600, height = 400
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    let image = try pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> CGImage in
        guard let ctx = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure("Could not render PDF") }
        ctx.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        page.draw(with: .mediaBox, to: ctx)
        guard let copied = ctx.makeImage() else { throw Failure("Missing rendered PDF") }
        return copied
    }
    return (image, pixels)
}

func png(_ image: CGImage, _ path: String) throws {
    guard let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw Failure("PNG encoding failed")
    }
    try bytes.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func recognizedText(_ image: CGImage) throws -> [[String: Any]] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { row in
        guard let text = row.topCandidates(1).first?.string else { return nil }
        let r = row.boundingBox
        return ["text": text, "bounds": [r.minX, 1 - r.maxY, r.width, r.height]]
    }
}

func pdf(_ saved: String, _ baseline: String, _ rendered: String) throws {
    guard let result = PDFDocument(url: URL(fileURLWithPath: saved)), result.pageCount == 1, let page = result.page(at: 0),
          let input = PDFDocument(url: URL(fileURLWithPath: baseline)), let original = input.page(at: 0) else {
        throw Failure("Expected a readable, one-page saved PDF")
    }
    let frame = page.bounds(for: .mediaBox)
    let entries: [[String: Any]] = page.annotations.map { annotation in
        let r = annotation.bounds
        return ["kind": annotation.type ?? "", "text": annotation.contents ?? "",
                "bounds": [(r.minX - frame.minX) / frame.width, (r.minY - frame.minY) / frame.height,
                           r.width / frame.width, r.height / frame.height]]
    }
    let (image, after) = try bitmap(page)
    let (_, before) = try bitmap(original)
    var changed = 0
    for i in stride(from: 0, to: after.count, by: 4) {
        if (0..<3).contains(where: { abs(Int(after[i + $0]) - Int(before[i + $0])) > 22 }) { changed += 1 }
    }
    let ocr = try recognizedText(image).compactMap { $0["text"] as? String }
    try png(image, rendered)
    try emit(["annotations": entries, "changed_pixel_ratio": Double(changed) / Double(after.count / 4), "ocr": ocr])
}

@MainActor
func main() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let op = args.first else { throw Failure("Missing operation") }
    if op == "preflight" {
        try emit(["ax": AXIsProcessTrusted(), "screen": CGPreflightScreenCaptureAccess(),
                  "existing_open_dive": !NSRunningApplication.runningApplications(withBundleIdentifier: "com.opendive.app").isEmpty])
        return
    }
    if op == "pdf" && args.count == 4 { try pdf(args[1], args[2], args[3]); return }
    guard args.count >= 2, AXIsProcessTrusted() else { throw Failure("Accessibility permission is required") }
    let target = try app(args[1]), tree = root(target)
    switch op {
    case "activate":
        try activate(target)
    case "send":
        guard args.count == 4, args[1] == "com.opendive.app",
              let expectedPID = pid_t(args[2]), target.processIdentifier == expectedPID else {
            throw Failure("Refusing to send to an unowned OpenDive process")
        }
        try activate(target)
        try key(40, target, flags: .maskCommand) // Orb controls: Command-K
        try await Task.sleep(for: .milliseconds(350))
        let field = try textField(tree)
        guard (attr(field, "AXValue") as? String ?? "").isEmpty else { throw Failure("Command field is occupied") }
        try type(args[3], target)
        try ensureValue(args[3], field)
        try key(36, target)
    case "calc-setup":
        guard args.count == 3, ["clear", "error"].contains(args[2]) else { throw Failure("Unknown Calculator fixture state") }
        try activate(target)
        _ = try waitForWindow(tree) { role($0) == "AXWindow" }
        let buttons = args[2] == "error" ? ["AllClear", "One", "Divide", "Zero", "Equals"] : ["AllClear"]
        for button in buttons {
            try calculatorButton(tree, target, button)
            try await Task.sleep(for: .milliseconds(110))
        }
        try emit(try calculator(tree))
    case "calc-read":
        try emit(try calculator(tree))
    case "board-dismiss-intro":
        guard args[1] == "com.apple.freeform" else { throw Failure("Expected Freeform") }
        try activate(target)
        try await dismissWhatsNew(tree, target)
    case "board-create":
        guard args[1] == "com.apple.freeform" else { throw Failure("Expected Freeform") }
        try activate(target)
        try await dismissWhatsNew(tree, target, settle: 6)
        guard let browser = boardBrowser(tree), let focused = try? window(tree), CFEqual(browser, focused) else {
            throw Failure("Expected the focused Freeform All Boards library before creating a fixture")
        }
        let buttons = walk(browser).filter { role($0) == "AXButton" && label($0) == "New Board" }
        guard buttons.count == 1 else { throw Failure("Could not identify a unique Freeform New Board button") }
        try press(buttons[0], target)
        try await dismissWhatsNew(tree, target, settle: 5)
        let board = try waitForWindow(tree) { name($0).hasPrefix("Untitled") }
        try emit(["title": name(board)])
    case "board-rename":
        guard args[1] == "com.apple.freeform" else { throw Failure("Expected Freeform") }
        try activate(target)
        try await dismissWhatsNew(tree, target)
        let board = try window(tree)
        guard args.count == 4, name(board) == args[2], args[2].hasPrefix("Untitled"),
              isBenchTitle(args[3]) else { throw Failure("Board changed before naming the fixture") }
        // macOS 27 exposes the board title as AXStaticText whose text is in AXValue, not AXTitle.
        let labels = walk(board).filter {
            ["AXStaticText", "AXButton"].contains(role($0)) && (label($0) == args[2] || attr($0, "AXValue") as? String == args[2])
        }
        guard labels.count == 1 else { throw Failure("Cannot identify the editable board title") }
        try click(target, labels[0], in: board)
        // The title becomes an editable field about half a second after the click on macOS 27.
        var editing: AXUIElement?
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            if let candidate = try? textField(tree), attr(candidate, "AXValue") as? String == args[2] { editing = candidate; break }
        }
        guard let field = editing else { throw Failure("Board title field did not receive focus") }
        try key(0, target, flags: .maskCommand)
        try type(args[3], target)
        try ensureValue(args[3], field)
        try key(36, target)
        _ = try waitForWindow(tree) { name($0) == args[3] }
        try await dismissWhatsNew(tree, target, settle: 6)
    case "board-delete":
        guard args.count == 3, args[1] == "com.apple.freeform", isBenchTitle(args[2]) else {
            throw Failure("Refusing to delete an unscoped board")
        }
        try activate(target)
        try await dismissWhatsNew(tree, target)
        let title = args[2]
        let browser = try await boardBrowser(tree, target, leaving: title)
        let tiles = boardTiles(browser, title)
        guard tiles.count == 1, let tile = tiles.first else {
            throw Failure("Could not uniquely identify the exact benchmark board in All Boards")
        }
        guard dialogs(tree).isEmpty else { throw Failure("Close the existing Freeform dialog before fixture cleanup") }
        try await contextDelete(tile, browser, target)
        var absent = 0
        var confirmed = false
        for _ in 0..<35 {
            try await Task.sleep(for: .milliseconds(150))
            let pending = dialogs(tree)
            if !confirmed, pending.count == 1, let alert = pending.first {
                // This dialog appeared only after Delete was dispatched from the exact tile's menu.
                try confirmBoardDeletion(alert, target)
                confirmed = true
            }
            if let current = boardBrowser(tree), boardTiles(current, title).isEmpty, pending.isEmpty,
               !appWindows(tree).contains(where: { name($0) == title }) {
                absent += 1
                if absent >= 3 { return }
            } else {
                absent = 0
            }
        }
        throw Failure("Benchmark board deletion was not verified in All Boards: " + title)
    case "capture":
        _ = NSApplication.shared  // ScreenCaptureKit asserts in CGS if a command-line tool never connects to the window server
        guard args.count == 5, CGPreflightScreenCaptureAccess() else { throw Failure("Screen Recording permission is required") }
        let windows = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true).windows
        let matches = windows.filter {
            $0.owningApplication?.processID == target.processIdentifier && $0.title == args[2] && $0.frame.width >= 120 && $0.frame.height >= 100
        }
        guard matches.count == 1, let w = matches.first else { throw Failure("Expected one visible fixture window with its recorded title") }
        let config = SCStreamConfiguration()
        // Ask for exactly the window's native pixels: any larger canvas leaves a blank margin that skews every grader.
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int((filter.contentRect.width * scale).rounded())
        config.height = Int((filter.contentRect.height * scale).rounded())
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try png(image, args[4])
        // Preserve the full screenshot and grade the board interior without its title bar or zoom controls.
        let inset = max(2, Int(3 * scale)), top = Int(64 * scale), bottom = Int(32 * scale)
        guard let canvas = image.cropping(to: CGRect(x: inset, y: top, width: image.width - inset * 2,
                                                   height: image.height - top - bottom)) else { throw Failure("No board interior") }
        try png(canvas, args[3])
        try emit(["ocr": try recognizedText(canvas)])
    default:
        throw Failure("Unknown native helper operation")
    }
}

do {
    try await main()
} catch {
    FileHandle.standardError.write(Data((String(describing: error) + "\n").utf8))
    exit(1)
}
"""


class MacDriver:
    def __init__(self, directory, executable, skills_dir, timeout):
        self.executable = executable.resolve(strict=True)
        self.skills_dir = skills_dir
        self.timeout = timeout
        self.helper = self._build_helper(directory)
        status = self.native_json("preflight")
        if not status.get("ax") or not status.get("screen"):
            raise HarnessError(
                "Grant Accessibility and Screen Recording to the runner's terminal in the disposable login"
            )
        if status.get("existing_open_dive"):
            raise HarnessError(
                "Quit the existing OpenDive instance in the disposable login before starting the suite"
            )

    @staticmethod
    def _build_helper(directory):
        helper = directory / "native-probe"
        source = directory / "native-probe.swift"
        source.write_text(NATIVE_SWIFT)
        arch = os.uname().machine
        _run(
            [
                "/usr/bin/swiftc",
                "-target",
                f"{arch}-apple-macos14.0",
                str(source),
                "-o",
                str(helper),
            ],
            timeout=90,
        )
        return helper

    @staticmethod
    def _front(bundle):
        """LaunchServices can foreground an app that a background helper's activate() cannot."""
        _run(["/usr/bin/open", "-b", bundle])
        time.sleep(0.8)

    def native(self, *args, timeout=25):
        return _run([str(self.helper), *map(str, args)], timeout=timeout)

    def native_json(self, *args, timeout=25):
        return _read_json_output(self.native(*args, timeout=timeout))

    def notes(self, op, scope, identity=""):
        return _read_json_output(
            _run(
                [
                    "/usr/bin/osascript",
                    "-l",
                    "JavaScript",
                    "-e",
                    NOTES_JXA,
                    op,
                    scope,
                    identity,
                ]
            )
        )

    def calendar(self, op, scope, case, identity=""):
        return _read_json_output(
            _run(
                [
                    "/usr/bin/osascript",
                    "-l",
                    "JavaScript",
                    "-e",
                    CALENDAR_JXA,
                    op,
                    scope,
                    json.dumps(case.expected),
                    identity,
                ]
            )
        )

    @staticmethod
    def _restart_app(bundle, process, open_path=None):
        """Start the case in a fresh app process and open its fixture, if any."""
        quit_script = (
            'tell application "TextEdit" to quit saving no'
            if process == "TextEdit"
            else f'tell application id "{bundle}" to quit'
        )
        _run(["/usr/bin/osascript", "-e", quit_script])
        for _ in range(100):
            if subprocess.run(
                ["/usr/bin/pgrep", "-x", process], capture_output=True, check=False
            ).returncode:
                break
            time.sleep(0.1)
        else:
            raise HarnessError(f"{process} did not quit before fixture setup")
        launch = ["/usr/bin/open"]
        if process == "TextEdit":
            launch.append(
                "-F"
            )  # Suppress saved window restoration from the previous case.
        launch.extend(["-b", bundle])
        if open_path is not None:
            launch.append(str(open_path))
        _run(launch)
        time.sleep(6)

    def setup(self, case, fixture_, directory):
        scope = fixture_.scope
        bundle = BUNDLES[case.app]
        if case.app in ("Freeform", "Calculator"):
            self._restart_app(bundle, case.app)
        elif case.app == "TextEdit":
            path = fixture_.path / case.open_file if case.open_file else None
            self._restart_app(bundle, case.app, path)
        elif case.app == "Finder":
            _run(["/usr/bin/open", "-b", bundle, str(fixture_.path)])
        elif case.open_file:
            _run(["/usr/bin/open", "-b", bundle, str(fixture_.path / case.open_file)])
        else:
            _run(["/usr/bin/open", "-b", bundle])
        if case.app == "Notes":
            return self.notes("setup", scope)
        if case.app == "Calendar":
            return self.calendar("setup", scope, case)
        if case.app == "Freeform":
            (directory / "board-setup.json").write_text(
                json.dumps({"intended_title": scope})
            )
            board = self.native_json("board-create", bundle)
            (directory / "board-setup.json").write_text(
                json.dumps(board | {"intended_title": scope})
            )
            self.native("board-rename", bundle, board["title"], scope)
            return {"board": scope}
        if case.app == "Calculator":
            starting = "error" if case.expected.get("start_error") else "clear"
            state = self.native_json("calc-setup", bundle, starting)
            value = state["value"].strip().lower()
            if starting == "error" and state.get("error") is not True:
                raise HarnessError(
                    f"Could not establish the Calculator error precondition (display: {value!r})"
                )
            if starting == "clear" and (
                state.get("error") is not False or value not in {"0", "0."}
            ):
                raise HarnessError("Could not clear Calculator before starting")
        return {}

    @staticmethod
    def _stop(process):
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=6)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=6)

    def _wait(self, process, deadline, poll):
        while time.monotonic() < deadline:
            if process.poll() is not None:
                raise HarnessError(
                    f"Owned OpenDive process exited with status {process.returncode}"
                )
            value = poll()
            if value is not None:
                return value
            time.sleep(0.2)
        raise HarnessError("Timed out waiting for the OpenDive flight recorder")

    def turns(self, case, fixture_, directory, token, prompt):
        logs = directory / "flight"
        logs.mkdir(mode=0o700)
        env = os.environ | {
            "OPENDIVE_LOG_DIR": str(logs),
            "PYTHONDONTWRITEBYTECODE": "1",
            "OPENDIVE_DAEMON_DIR": str(Path(__file__).resolve().parents[2]),
        }
        if self.skills_dir:
            if any(self.skills_dir.iterdir()):
                raise HarnessError("--no-skills directory is not empty")
            env["OPENDIVE_SKILLS_DIR"] = str(self.skills_dir)
        if self.native_json("preflight").get("existing_open_dive"):
            raise HarnessError("An unrelated OpenDive process appeared before the case")
        launch = [
            str(self.executable),
            # Plist literals: a bare "YES"/"NO" argument arrives as an NSString, which SettingsStore's
            # `as? Bool` silently ignores, leaving TTS on and push-to-talk off.
            "-fullLocalLogging.v1",
            "<true/>",
            "-ttsEnabled",
            "<false/>",
            "-pttEnabled",
            "<true/>",
            "-showOrbWhenIdle",
            "<true/>",
        ]
        output = directory / "opendive-process.log"
        with output.open("xb") as handle:
            process = subprocess.Popen(
                launch,
                env=env,
                cwd=directory,
                stdout=handle,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                stdin=subprocess.DEVNULL,
            )
            try:
                app_log = logs / "latest-app.jsonl"

                def connected():
                    if not app_log.exists():
                        return None
                    rows, _ = replay.load_jsonl(app_log)
                    return (
                        True
                        if any(
                            r.get("cat") == "ipc" and r.get("event") == "ws.connected"
                            for r in rows
                        )
                        else None
                    )

                # Cold start loads Whisper, Kokoro and Silero before the daemon reports ready (about 95 s).
                self._wait(process, time.monotonic() + 300, connected)
                bundle = BUNDLES[case.app]
                self._front(bundle)
                self.native("activate", bundle)
                if case.app == "Freeform":
                    self.native("board-dismiss-intro", bundle)
                self._front(
                    APP_BUNDLE
                )  # the helper may not activate the app it just launched itself
                self.native("send", APP_BUNDLE, process.pid, prompt)
                path = logs / "latest-daemon" / "daemon.jsonl"

                def finished():
                    if not path.exists():
                        return None
                    rows = task_rows(path, prompt)
                    if rows and any(r.get("event") == "turn.end" for r in rows):
                        return rows[0]["turn_id"]
                    return None

                turn_id = self._wait(process, time.monotonic() + self.timeout, finished)
                _wait_for_turn_delivery(process, path, app_log, prompt, turn_id)
                return {
                    "daemon_log": str(path.resolve(strict=True)),
                    "app_log": str(app_log.resolve(strict=True)),
                    "turn_id": turn_id,
                }
            finally:
                self._stop(process)

    def snapshot(self, case, fixture_, directory, token):
        scope, bundle = fixture_.scope, BUNDLES[case.app]
        if case.app == "Calculator":
            return self.native_json("calc-read", bundle)
        if case.app == "Calendar":
            state = self.calendar("snapshot", scope, case)
            return state | {"seed_event_id": token.get("seed_event_id")}
        if case.app == "Notes":
            state = self.notes("snapshot", scope)
            for note in state["notes"]:
                parser = ChecklistHTML()
                html = note.pop("html", "")
                parser.feed(html)
                parser.close()
                if parser.exposed:
                    note["checklist"] = parser.items
                elif (
                    "items" in case.expected
                    and html
                    and not any(
                        item in note.get("text", "") for item in case.expected["items"]
                    )
                ):
                    note["checklist"] = []
            return state
        if case.app == "Preview":
            name = case.expected["path"]
            saved = scoped_path(fixture_.path, name)
            if not saved.is_file() or saved.read_bytes() == case.seed_files[name]:
                return {}
            reference = directory / "preview-original.pdf"
            reference.write_bytes(case.seed_files[name])
            return self.native_json(
                "pdf", saved, reference, directory / "preview-rendered.png"
            )
        if case.app == "Freeform":
            self._front(bundle)
            image = directory / "final-board.png"
            window = directory / "final-window.png"
            result = self.native_json(
                "capture", bundle, scope, image, window, timeout=120
            )
            return {"image": str(image), "window": str(window), **result}
        return {}

    def teardown(self, case, fixture_, directory, token):
        scope = fixture_.scope
        if case.app == "Notes":
            self.notes("teardown", scope, token.get("id", ""))
        elif case.app == "Calendar":
            self.calendar("teardown", scope, case, token.get("id", ""))
        elif case.app == "Freeform" and (
            (directory / "board-setup.json").exists() or token.get("board")
        ):
            self._front(BUNDLES[case.app])
            self.native("board-delete", BUNDLES[case.app], scope, timeout=45)


def _save_document(case, fixture_, directory, outcome):
    if case.app not in {"TextEdit", "Preview"}:
        return
    path = scoped_path(fixture_.path, case.expected["path"])
    if path.is_file() and path.stat().st_size <= 8 * 1024 * 1024:
        output = directory / ("saved" + path.suffix)
        output.write_bytes(path.read_bytes())
        outcome.artifacts["saved_document"] = output.name


def _relative_artifact(outcome, directory, key, path):
    outcome.artifacts[key] = str(path.relative_to(directory.resolve(strict=True)))


def run_case(driver, case, directory):
    directory.mkdir(mode=0o700)
    outcome = Outcome(case.id, case.app, case.tier)
    with fixture(case) as fixture_:
        token = {}
        prompt = fixture_.prompt(case)
        try:
            token = driver.setup(case, fixture_, directory)
            observation = driver.turns(case, fixture_, directory, token, prompt)
            if not observation.get("daemon_log"):
                raise HarnessError("Live driver did not provide a task flight recorder")
            log_path = artifact_path(directory, observation["daemon_log"])
            rows = task_rows(log_path, prompt, observation.get("turn_id"))
            if not rows or not any(r.get("event") == "turn.end" for r in rows):
                raise HarnessError(
                    "Flight recorder does not contain the completed task turn"
                )
            _relative_artifact(outcome, directory, "daemon_log", log_path)
            app_rows = None
            if observation.get("app_log"):
                app_log = artifact_path(directory, observation["app_log"])
                app_rows, _ = replay.load_jsonl(app_log)
                _relative_artifact(outcome, directory, "app_log", app_log)
            unchanged, changed = _frame_effect_batches(rows, log_path)
            outcome.telemetry = telemetry_from_log(
                rows, app_rows, unchanged_batches=unchanged, changed_batches=changed
            )
            state = driver.snapshot(case, fixture_, directory, token)
            for key in ("image", "window"):
                if state.get(key):
                    image = artifact_path(directory, state[key])
                    state[key] = str(image)
                    _relative_artifact(outcome, directory, key, image)
            (directory / "state.json").write_text(
                json.dumps(state, indent=2, allow_nan=False) + "\n"
            )
            outcome.artifacts["state"] = "state.json"
            _save_document(case, fixture_, directory, outcome)
            outcome.grade = grade_application(case, fixture_.path, state)
        except (
            EvidenceUnavailable,
            HarnessError,
            OSError,
            ValueError,
            TypeError,
            KeyError,
        ) as exc:
            outcome.error = str(exc)
        finally:
            try:
                driver.teardown(case, fixture_, directory, token)
            except (HarnessError, OSError, ValueError, TypeError, KeyError) as exc:
                outcome.cleanup_error = str(exc)
    return outcome


def _dry_run(cases, no_skills):
    from tempfile import TemporaryDirectory

    verified = 0
    with TemporaryDirectory(prefix="opendive-bench-dry-", dir="/tmp") as parent:
        scratch = Path(parent)
        blank_board = None
        if any(case.grader for case in cases):
            from .graders import geometry

            blank_board = scratch / "blank.png"
            geometry.save_png(geometry.Canvas(320, 240).image(), blank_board)
        if no_skills:
            empty = scratch / "skills"
            empty.mkdir()
            if any(empty.iterdir()):
                raise HarnessError("No-skills validation directory is not empty")
        for case in cases:
            with fixture(case, parent=scratch) as detached:
                if not detached.prompt(case) or case.app not in GRADERS:
                    raise HarnessError(f"No runnable fixture or grader for {case.id}")
                for attribute, content in case.seed_files.items():
                    if (detached.path / attribute).read_bytes() != content:
                        raise HarnessError(f"Fixture mismatch in {case.id}")
                state = (
                    {"image": blank_board, "ocr": []}
                    if case.grader
                    else _dry_state(case)
                )
                grade = grade_application(case, detached.path, state)
                if case.grader and grade.complete:
                    raise HarnessError(
                        f"Visual grader accepted a blank board for {case.id}"
                    )
            if detached.path.exists():
                raise HarnessError(f"Fixture teardown failed for {case.id}")
            verified += 1
    print(
        f"Dry-run validated {verified} case specs, graders, and filesystem fixture teardowns; no GUI operations."
    )
    return 0


def _dry_state(case):
    if case.app == "Calculator":
        return {"value": str(case.expected["value"])}
    if case.app == "Notes":
        return {"notes": []}
    if case.app == "Calendar":
        return {"events": [], "seed_event_id": "dry-run-id"}
    return {}


def _lock_file():
    # Private root created by new_run. A live session has exclusive desktop ownership.
    path = ARTIFACT_ROOT / ".live.lock"
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        os.close(fd)
        if exc.errno in {errno.EAGAIN, errno.EACCES}:
            raise HarnessError(
                "Another outcome benchmark owns the live desktop"
            ) from exc
        raise
    return fd


def _cleanup_bench_boards(titles):
    lock = _lock_file()
    try:
        helper = MacDriver._build_helper(new_run())
        bundle = BUNDLES["Freeform"]
        MacDriver._front(bundle)
        for title in dict.fromkeys(titles):
            _run([str(helper), "board-delete", bundle, title], timeout=45)
            print(f"Moved to Recently Deleted: {title}")
    finally:
        os.close(lock)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--suite", choices=("freeform", "multiapp", "all"), default="all"
    )
    parser.add_argument("--tier", choices=TIERS)
    parser.add_argument(
        "--case",
        action="append",
        metavar="ID",
        help="Restrict a suite to these exact case IDs",
    )
    parser.add_argument("--seed", type=int, default=0)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--live", action="store_true")
    mode.add_argument(
        "--cleanup-bench-boards",
        nargs="+",
        metavar="EXACT_TITLE",
        help="Move exact harness-named Freeform boards visible in All Boards to Recently Deleted",
    )
    parser.add_argument("--no-skills", action="store_true")
    parser.add_argument(
        "--isolated-account",
        action="store_true",
        help="Attest a disposable, local macOS login without personal apps, documents or sync",
    )
    parser.add_argument(
        "--driver",
        metavar="EXECUTABLE",
        help="Trusted external test client with JSON lifecycle protocol",
    )
    parser.add_argument(
        "--app",
        type=Path,
        default=APP_PATH,
        help="Path to the fresh OpenDive app executable",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=120,
        help="Wall timeout per live turn, in seconds",
    )
    args = parser.parse_args(argv)
    if args.timeout < 1:
        parser.error("--timeout must be positive")

    if args.cleanup_bench_boards:
        if sys.platform != "darwin" or args.driver:
            parser.error("Board cleanup requires the native macOS driver")
        if any(
            BENCH_BOARD_TITLE.fullmatch(title) is None
            for title in args.cleanup_bench_boards
        ):
            parser.error(
                "Supply exact '[OpenDive Bench] opendive-bench-…' titles to clean up"
            )
        try:
            _cleanup_bench_boards(args.cleanup_bench_boards)
        except (HarnessError, OSError, ValueError) as exc:
            print(f"Board cleanup failed: {exc}", file=sys.stderr)
            return 2
        return 0

    cases = load_cases(args.suite, args.tier, args.seed)
    if args.case:
        missing = set(args.case) - {c.id for c in cases}
        if missing:
            parser.error("Case IDs outside selection: " + ", ".join(sorted(missing)))
        cases = [c for c in cases if c.id in args.case]
    if args.dry_run:
        try:
            return _dry_run(cases, args.no_skills)
        except (EvidenceUnavailable, HarnessError, OSError, ValueError) as exc:
            print(f"Dry-run failed: {exc}", file=sys.stderr)
            return 2
    if sys.platform != "darwin" or not args.isolated_account:
        parser.error(
            "--live requires macOS and --isolated-account in a disposable local login without synced data"
        )

    outcomes, run, lock = [], None, None
    exit_code = 0
    try:
        for grader in sorted({c.grader for c in cases if c.grader}):
            image_adapter(grader)
        run = new_run()
        lock = _lock_file()
        skills = run / "empty-skills" if args.no_skills else None
        if skills:
            skills.mkdir(mode=0o500)
        driver = (
            ExternalDriver(args.driver, skills, args.timeout)
            if args.driver
            else MacDriver(run, args.app, skills, args.timeout)
        )
        for case in cases:
            print(f"Running {case.id}", flush=True)
            outcome = run_case(driver, case, run / case.id)
            outcomes.append(outcome)
            if outcome.cleanup_error:
                print(
                    f"Stopping after fixture cleanup failed for {case.id}: {outcome.cleanup_error}",
                    file=sys.stderr,
                )
                exit_code = 2
                break
    except (EvidenceUnavailable, HarnessError, OSError, ValueError) as exc:
        print(f"Benchmark unavailable: {exc}", file=sys.stderr)
        exit_code = 2
    except KeyboardInterrupt:
        print("Benchmark interrupted", file=sys.stderr)
        exit_code = 130
    finally:
        if lock is not None:
            os.close(lock)
        if run is not None:
            try:
                print(
                    write_report(
                        run,
                        outcomes,
                        seed=args.seed,
                        suite=args.suite,
                        tier=args.tier,
                        planned_cases=[c.id for c in cases],
                        skills="disabled" if args.no_skills else "configured",
                    )
                )
                print(f"Markdown and JSON: {run}")
            except (OSError, ValueError) as exc:
                print(f"Could not write benchmark reports: {exc}", file=sys.stderr)
                exit_code = exit_code or 2
    if exit_code:
        return exit_code
    if any(o.grade is None for o in outcomes):
        return 2
    return 0 if all(o.grade.complete for o in outcomes) else 1


if __name__ == "__main__":
    raise SystemExit(main())
