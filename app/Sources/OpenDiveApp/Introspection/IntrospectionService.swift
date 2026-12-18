// ABOUTME: v1.3 on-demand introspection (menu bar, AX subtree, Vision OCR) and native commands (menu_select, ax_action)
// ABOUTME: on its own queue with hard per-request deadlines. Never touches the frame/AX/executor hot paths' queues.

import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import OpenDiveCore
import Vision
import os

/// The last full-viewport frame sent to the model (already redacted): what `visual_ocr` reads and whose app every
/// `introspect.result` must name. Recorded by FramePipeline with one lock + one retain (0 ms on the frame path).
struct SentFrame: @unchecked Sendable {
    let jpeg: Data
    let pixelSize: CGSize
    let mapper: CoordinateMapper
    let frontmost: FrontmostAppInfo?
    /// Redacted regions in 0..1000 frame coordinates (OCR results inside them are dropped).
    let redacted: [[Int]]
}

final class IntrospectionService: @unchecked Sendable {
    private let log = Logger(subsystem: "com.opendive.app", category: "introspect")
    /// Separate from `com.opendive.ax` (per-frame snapshots) and the executor task: introspection never delays them.
    private let queue = DispatchQueue(label: "com.opendive.introspect", qos: .userInitiated)
    private let ax: AXSnapshotter
    private let lock = NSLock()
    private var frame: SentFrame?
    private var frontKey: String?
    private var menus = ScopedHandleTable<MenuHandle>(prefix: "m")
    private var elements = ScopedHandleTable<AXUIElement>(prefix: "x")
    private var blocklist = SensitiveAppBlocklist(names: SensitiveAppBlocklist.defaultNames)

    struct MenuHandle {
        let element: AXUIElement
        let entry: MenuEntry
    }

    init(ax: AXSnapshotter) {
        self.ax = ax
    }

    func setBlocklist(_ list: SensitiveAppBlocklist) {
        lock.withLock { blocklist = list }
    }

    // MARK: Frame bookkeeping (frame path: O(1))

    /// A full-viewport frame left for the model. A different app or window invalidates the scoped `mN` / `xN` ids.
    func noteFrame(_ sent: SentFrame) {
        let key = sent.frontmost.map { "\($0.bundleId ?? $0.name)|\($0.windowTitle ?? "")" }
        lock.withLock {
            frame = sent
            if key != frontKey {
                frontKey = key
                menus.reset(pid: nil)
                elements.reset(pid: nil)
            }
        }
    }

    // MARK: introspect.request

    func handle(_ request: IntrospectRequestPayload, reply: @escaping @Sendable (IntrospectResultPayload) -> Void) {
        queue.async { [self] in
            let start = MachClock.nowNs()
            let result = run(request, deadline: CFAbsoluteTimeGetCurrent() + request.budget, start: start)
            Flight.rec("introspect", "result", [
                "request_id": .string(request.requestId), "kind": .string(request.kind.rawValue),
                "status": .string(result.status.rawValue), "complete": .bool(result.complete), "items": .of(result.items.count),
                "elapsed_ms": .of(result.elapsedMs), "error": .of(result.error), "app": .of(result.app?.name),
            ])
            reply(result)
        }
    }

    private func run(_ request: IntrospectRequestPayload, deadline: CFAbsoluteTime, start: UInt64) -> IntrospectResultPayload {
        let (sent, list) = lock.withLock { (frame, blocklist) }
        let elapsed = { MachClock.ms(from: start, to: MachClock.nowNs()) }
        guard let sent, let app = sent.frontmost else {
            return .failure(request, app: nil, elapsedMs: elapsed(), error: "no frame has been sent yet")
        }
        guard let running = NSWorkspace.shared.frontmostApplication,
              running.bundleIdentifier == app.bundleId || (app.bundleId == nil && running.localizedName == app.name) else {
            return .failure(request, app: app, elapsedMs: elapsed(), error: "frontmost app changed since the last frame")
        }
        if list.isBlocked(ownerName: app.name, bundleId: app.bundleId) {
            return .failure(request, app: app, elapsedMs: elapsed(), error: "app is redacted (sensitive app)")
        }
        guard AXIsProcessTrusted() || request.kind == .visualOcr else {
            return .failure(request, app: app, elapsedMs: elapsed(), error: "accessibility permission not granted")
        }
        let outcome: (items: [JSONValue], complete: Bool, error: String?)
        switch request.kind {
        case .menuBar: outcome = menuBar(request, pid: running.processIdentifier, deadline: deadline)
        case .axSubtree: outcome = axSubtree(request, pid: running.processIdentifier, frame: sent, deadline: deadline)
        case .visualOcr: outcome = ocr(request, frame: sent, deadline: deadline)
        }
        if let error = outcome.error, outcome.items.isEmpty {
            return .failure(request, app: app, elapsedMs: elapsed(), error: error)
        }
        return IntrospectResultPayload(requestId: request.requestId, kind: request.kind, status: outcome.complete ? .ok : .partial,
                                       app: app, complete: outcome.complete, elapsedMs: elapsed(), items: outcome.items,
                                       error: outcome.error)
    }

    // MARK: menu_bar

    private func menuBar(_ request: IntrospectRequestPayload, pid: pid_t, deadline: CFAbsoluteTime)
        -> (items: [JSONValue], complete: Bool, error: String?) {
        let walk = MenuWalker(pid: pid, deadline: deadline, prefix: request.pathPrefix ?? [])
        let (found, finished) = walk.run()
        if found.isEmpty, !finished { return ([], false, "menu bar did not answer in time") }
        let matching = found.filter {
            MenuMatch.hasPrefix($0.entry.path, request.pathPrefix ?? []) && MenuMatch.matches($0.entry.path, query: request.query)
        }
        let truncated = matching.count > request.clampedMaxItems
        var items: [JSONValue] = []
        lock.withLock {
            menus.reset(pid: pid)
            for handle in matching.prefix(request.clampedMaxItems) {
                let entry = handle.entry
                let id = menus.insert(handle)
                items.append(.object([
                    "id": .string(id), "path": .array(entry.path.map(JSONValue.string)), "enabled": .bool(entry.enabled),
                    "marked": .bool(entry.marked), "shortcut": entry.shortcut.map(JSONValue.string) ?? .null,
                ]))
            }
        }
        return (items, finished && !truncated, nil)
    }

    // MARK: ax_subtree

    private static let containerRoles: Set<String> = [
        "AXGroup", "AXImage", "AXLayoutItem", "AXLayoutArea", "AXPopover", "AXSheet", "AXToolbar", "AXScrollArea",
        "AXColorWell", "AXSplitGroup", "AXTabGroup", "AXList", "AXOutline", "AXTable", "AXRow", "AXWebArea", "AXRadioGroup",
        "AXValueIndicator", "AXHandle", "AXRuler",
    ]

    private func axSubtree(_ request: IntrospectRequestPayload, pid: pid_t, frame sent: SentFrame, deadline: CFAbsoluteTime)
        -> (items: [JSONValue], complete: Bool, error: String?) {
        let mapper = sent.mapper
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var roots: [AXUIElement] = []
        if let id = request.elementId {
            guard let root = resolveElement(id, pid: pid) else { return ([], true, "unknown element \(id); observe or inspect again") }
            roots = [root]
        } else {
            let focused: AXUIElement? = Self.copy(appElement, kAXFocusedWindowAttribute) ?? Self.copy(appElement, kAXMainWindowAttribute)
            let windows: [AXUIElement] = Self.copy(appElement, kAXWindowsAttribute) ?? []
            roots = focused.map { [$0] } ?? []
            roots += windows.filter { w in !roots.contains { CFEqual($0, w) } }
        }
        let roi = request.normalizedROI
        let region = roi.map { $0.globalRect(in: mapper.displayBounds) } ?? mapper.displayBounds
        let allRoles = request.allRoles ?? true
        let maxDepth = request.clampedDepth
        let maxItems = request.clampedMaxItems
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute,
                          kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute, kAXEnabledAttribute,
                          kAXSelectedAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute] as CFArray

        struct Pending { let element: AXUIElement; let depth: Int }
        var queueOfNodes = roots.map { Pending(element: $0, depth: 0) }
        var head = 0
        var found: [(AXUIElement, [String: JSONValue])] = []
        var truncated = false
        while head < queueOfNodes.count {
            if CFAbsoluteTimeGetCurrent() >= deadline { truncated = true; break }
            let node = queueOfNodes[head]
            head += 1
            AXUIElementSetMessagingTimeout(node.element, Float(max(0.005, min(0.03, deadline - CFAbsoluteTimeGetCurrent()))))
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node.element, attributes, AXCopyMultipleAttributeOptions(rawValue: 0),
                                                         &valuesRef) == .success,
                  let v = valuesRef as? [AnyObject], v.count == 12 else { continue }
            let role = v[0] as? String, subrole = v[1] as? String
            if AXValueText.isSecure(role: role, subrole: subrole) { continue } // never read, never listed
            let frame = Self.frame(position: v[9], size: v[10])
            let inRegion = frame.map { $0.width > 1 && $0.height > 1 && $0.intersects(region) } ?? false
            if let frame, frame.width > 1, frame.height > 1, !frame.intersects(region), node.depth > 0 { continue }
            let label = Self.text(v[3]) ?? Self.text(v[4])
            let interactive = role.map(AXSnapshotter.interactiveRoles.contains) ?? false
            let container = role.map(Self.containerRoles.contains) ?? false
            let interesting = allRoles ? (interactive || container || label != nil) : interactive
            let isRootWindow = node.depth == 0 && request.elementId == nil
            if !isRootWindow, inRegion, interesting, let frame, let bounds = mapper.normalizedBounds(frame),
               !sent.redacted.contains(where: { VisionGeometry.overlaps($0, bounds) }) {
                if found.count >= maxItems { truncated = true; break }
                var item: [String: JSONValue] = ["role": .string(role ?? "AXUnknown"), "bounds": .array(bounds.map { .number(Double($0)) })]
                if let d = Self.text(v[2]) { item["role_description"] = .string(d) }
                if let label { item["label"] = .string(label) }
                if let help = Self.text(v[5]) { item["help"] = .string(help) }
                if let value = AXValueText.describe(v[6]) { item["value"] = value }
                if let enabled = v[7] as? Bool { item["enabled"] = .bool(enabled) }
                if let selected = v[8] as? Bool, selected { item["selected"] = .bool(true) }
                var names: CFArray?
                if AXUIElementCopyActionNames(node.element, &names) == .success, let list = names as? [String], !list.isEmpty {
                    item["actions"] = .array(list.filter { $0.hasPrefix("AX") }.prefix(8).map(JSONValue.string))
                }
                found.append((node.element, item))
            }
            if node.depth < maxDepth, let children = v[11] as? [AXUIElement] {
                queueOfNodes.append(contentsOf: children.map { Pending(element: $0, depth: node.depth + 1) })
            }
        }
        let complete = !truncated && head >= queueOfNodes.count
        var items: [JSONValue] = []
        lock.withLock {
            elements.reset(pid: pid)
            for (element, var item) in found {
                item["id"] = .string(elements.insert(element))
                items.append(.object(item))
            }
        }
        return (items, complete, nil)
    }

    // MARK: visual_ocr

    private func ocr(_ request: IntrospectRequestPayload, frame: SentFrame, deadline: CFAbsoluteTime)
        -> (items: [JSONValue], complete: Bool, error: String?) {
        guard let source = CGImageSourceCreateWithData(frame.jpeg as CFData, nil),
              let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return ([], true, "frame could not be decoded") }
        let roi = request.normalizedROI
        let size = CGSize(width: full.width, height: full.height)
        let image = roi.flatMap { full.cropping(to: VisionGeometry.pixelRect($0, imageSize: size)) } ?? full
        let vision = VNRecognizeTextRequest()
        vision.recognitionLevel = VisionGeometry.prefersAccurate(roi) ? .accurate : .fast
        vision.usesLanguageCorrection = vision.recognitionLevel == .accurate
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        DispatchQueue.global(qos: .userInitiated).async {
            do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([vision]) } catch { failure = error }
            done.signal()
        }
        if done.wait(timeout: .now() + max(0, deadline - CFAbsoluteTimeGetCurrent())) == .timedOut {
            vision.cancel()
            return ([], false, "text recognition exceeded \(Int(request.budget * 1000)) ms")
        }
        if let failure { return ([], true, "text recognition failed: \(failure.localizedDescription)") }
        var lines: [(bounds: [Int], text: String, confidence: Float)] = []
        for observation in vision.results ?? [] {
            guard let best = observation.topCandidates(1).first else { continue }
            let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let bounds = VisionGeometry.viewportBounds(observation.boundingBox, roi: roi)
            if frame.redacted.contains(where: { VisionGeometry.overlaps($0, bounds) }) { continue } // redaction labels
            lines.append((bounds, text, best.confidence))
        }
        lines.sort { ($0.bounds[1], $0.bounds[0]) < ($1.bounds[1], $1.bounds[0]) }
        let maxItems = request.clampedMaxItems
        let items = lines.prefix(maxItems).map { line -> JSONValue in
            .object(["text": .string(line.text), "bounds": .array(line.bounds.map { .number(Double($0)) }),
                     "confidence": .number((Double(line.confidence) * 100).rounded() / 100)])
        }
        return (Array(items), lines.count <= maxItems, nil)
    }

    // MARK: Native commands (called on the executor task; every AX call has a short timeout)

    enum NativeError: Error, CustomStringConvertible {
        case message(String)
        var description: String { if case .message(let m) = self { return m }; return "" }
    }

    /// `menu_select`: resolves `menu_id` (latest menu_bar result) or walks `path`, checks the app and `AXEnabled`, AXPress.
    func menuSelect(path: [String]?, menuId: String?) throws -> String {
        guard AXIsProcessTrusted() else { throw NativeError.message("menu_select: accessibility permission not granted") }
        guard let app = NSWorkspace.shared.frontmostApplication else { throw NativeError.message("menu_select: no frontmost app") }
        let pid = app.processIdentifier
        if lock.withLock({ blocklist }).isBlocked(ownerName: app.localizedName ?? "", bundleId: app.bundleIdentifier) {
            throw NativeError.message("menu_select: app is redacted (sensitive app)")
        }
        var target: MenuHandle?
        if let menuId {
            target = lock.withLock { menus.lookup(menuId, pid: pid) }
            if target == nil {
                throw NativeError.message("menu_select: unknown or stale menu_id \(menuId) (the app or window changed); discover commands again")
            }
        } else if let path, !path.isEmpty {
            let (found, _) = MenuWalker(pid: pid, deadline: CFAbsoluteTimeGetCurrent() + 0.25, prefix: path).run()
            target = found.first { $0.entry.path.count == path.count && MenuMatch.hasPrefix($0.entry.path, path) }
            if target == nil {
                throw NativeError.message("menu_select: no menu item \(path.joined(separator: " > ")) in \(app.localizedName ?? "the app"); discover commands to see the real titles")
            }
        } else {
            throw NativeError.message("menu_select: provide path or menu_id")
        }
        guard let item = target else { throw NativeError.message("menu_select: no target") }
        AXUIElementSetMessagingTimeout(item.element, 0.5)
        var enabled: AnyObject?
        if AXUIElementCopyAttributeValue(item.element, kAXEnabledAttribute as CFString, &enabled) == .success, (enabled as? Bool) == false {
            throw NativeError.message("menu_select: \(item.entry.path.joined(separator: " > ")) is disabled right now")
        }
        let status = AXUIElementPerformAction(item.element, kAXPressAction as CFString)
        let label = item.entry.path.joined(separator: " > ")
        switch status {
        case .success:
            return label
        case .cannotComplete:
            throw NativeError.message("menu_select: \(app.localizedName ?? "the app") did not confirm \(label) within 0.5 s (it may be showing a dialog); check the next frame before retrying")
        case .invalidUIElement:
            throw NativeError.message("menu_select: the menu changed; discover commands again")
        default:
            throw NativeError.message("menu_select: AXPress failed (\(status.rawValue)); open the menu with a click or use its keyboard shortcut")
        }
    }

    /// `ax_action` on an `eN` (latest frame) or `xN` (latest ax_subtree) element of the frontmost app.
    func axAction(elementId: String, action: NativeAXAction, value: String?) throws {
        guard AXIsProcessTrusted() else { throw NativeError.message("ax_action: accessibility permission not granted") }
        guard let app = NSWorkspace.shared.frontmostApplication else { throw NativeError.message("ax_action: no frontmost app") }
        if lock.withLock({ blocklist }).isBlocked(ownerName: app.localizedName ?? "", bundleId: app.bundleIdentifier) {
            throw NativeError.message("ax_action: app is redacted (sensitive app)")
        }
        guard let element = resolveElement(elementId, pid: app.processIdentifier) else {
            throw NativeError.message("ax_action: unknown or stale element \(elementId); observe or inspect again")
        }
        AXUIElementSetMessagingTimeout(element, 0.5)
        let role: String? = Self.copy(element, kAXRoleAttribute)
        let subrole: String? = Self.copy(element, kAXSubroleAttribute)
        if AXValueText.isSecure(role: role, subrole: subrole) { throw NativeError.message("ax_action: secure field blocked") }
        if action == .setValue {
            guard let value else { throw NativeError.message("ax_action: set_value needs value") }
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue else {
                throw NativeError.message("ax_action: this \(role ?? "element")'s value is not settable; use press or type_text")
            }
            let current: AnyObject? = Self.copy(element, kAXValueAttribute)
            let newValue: CFTypeRef = (current is NSNumber && Double(value) != nil) ? NSNumber(value: Double(value)!) : value as CFString
            let status = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, newValue)
            guard status == .success else { throw NativeError.message("ax_action: set_value failed (\(status.rawValue))") }
            return
        }
        guard let name = action.axName else { return }
        var names: CFArray?
        let available = AXUIElementCopyActionNames(element, &names) == .success ? (names as? [String] ?? []) : []
        guard available.contains(name) else {
            let list = available.filter { $0.hasPrefix("AX") }.joined(separator: ", ")
            throw NativeError.message("ax_action: \(role ?? "element") does not support \(action.rawValue)" + (list.isEmpty ? "" : " (supports \(list))"))
        }
        let status = AXUIElementPerformAction(element, name as CFString)
        switch status {
        case .success: return
        case .cannotComplete:
            throw NativeError.message("ax_action: the app did not confirm \(action.rawValue) within 0.5 s (it may be showing a dialog); check the next frame")
        default:
            throw NativeError.message("ax_action: \(action.rawValue) failed (\(status.rawValue))")
        }
    }

    /// Live frame of a scoped `xN` element (for `mouse_click(element_id: "x3")`).
    func liveFrame(of id: String) -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let element = lock.withLock({ elements.lookup(id, pid: pid) }) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.05)
        return Self.frame(position: Self.copy(element, kAXPositionAttribute), size: Self.copy(element, kAXSizeAttribute))
    }

    /// `eN` from the latest frame's snapshot, `xN` from the latest ax_subtree — only if it still belongs to `pid`.
    private func resolveElement(_ id: String, pid: pid_t) -> AXUIElement? {
        if id.hasPrefix("x") { return lock.withLock { elements.lookup(id, pid: pid) } }
        guard let element = ax.handle(for: id) else { return nil }
        var owner: pid_t = 0
        AXUIElementGetPid(element, &owner)
        return owner == pid ? element : nil
    }

    // MARK: AX helpers

    static func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func text(_ value: AnyObject?) -> String? {
        guard let s = value as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        return t.count > 120 ? String(t.prefix(120)) + "…" : t
    }

    static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
            return nil
        }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &extent) else {
            return nil
        }
        return CGRect(origin: origin, size: extent)
    }
}

/// Walks an app's `AXMenuBar` (works with zero windows) down to actionable leaf items, pruned by `prefix`.
struct MenuWalker {
    let pid: pid_t
    let deadline: CFAbsoluteTime
    let prefix: [String]
    /// Menus deeper than this (bar > menu > submenu > submenu) are not walked.
    static let maxDepth = 4

    /// Leaf items found, and whether the whole (pruned) tree was walked before the deadline.
    func run() -> (items: [IntrospectionService.MenuHandle], finished: Bool) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        guard let bar: AXUIElement = IntrospectionService.copy(app, kAXMenuBarAttribute),
              let titles: [AXUIElement] = IntrospectionService.copy(bar, kAXChildrenAttribute) else { return ([], true) }
        var out: [IntrospectionService.MenuHandle] = []
        var finished = true
        // Skip the Apple menu (index 0): it belongs to the system, not the app.
        for top in titles.dropFirst() {
            guard CFAbsoluteTimeGetCurrent() < deadline else { finished = false; break }
            AXUIElementSetMessagingTimeout(top, 0.05)
            guard let title: String = IntrospectionService.copy(top, kAXTitleAttribute), !title.isEmpty,
                  MenuMatch.mayContain([title], prefix: prefix) else { continue }
            if !walk(menuOwner: top, path: [title], depth: 1, into: &out) { finished = false; break }
        }
        return (out, finished)
    }

    private static let attributes = [kAXTitleAttribute, kAXEnabledAttribute, kAXMenuItemMarkCharAttribute,
                                     kAXMenuItemCmdCharAttribute, kAXMenuItemCmdModifiersAttribute,
                                     kAXMenuItemCmdVirtualKeyAttribute, kAXMenuItemCmdGlyphAttribute,
                                     kAXChildrenAttribute, kAXRoleAttribute] as CFArray

    /// Returns false when the deadline hit.
    private func walk(menuOwner: AXUIElement, path: [String], depth: Int, into out: inout [IntrospectionService.MenuHandle]) -> Bool {
        guard depth <= Self.maxDepth, let menus: [AXUIElement] = IntrospectionService.copy(menuOwner, kAXChildrenAttribute),
              let menu = menus.first, let items: [AXUIElement] = IntrospectionService.copy(menu, kAXChildrenAttribute) else { return true }
        for item in items {
            guard CFAbsoluteTimeGetCurrent() < deadline else { return false }
            AXUIElementSetMessagingTimeout(item, Float(max(0.005, min(0.03, deadline - CFAbsoluteTimeGetCurrent()))))
            var ref: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(item, Self.attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &ref) == .success,
                  let v = ref as? [AnyObject], v.count == 9, let title = (v[0] as? String)?.trimmingCharacters(in: .whitespaces),
                  !title.isEmpty else { continue } // separators have no title
            let itemPath = path + [title]
            guard MenuMatch.mayContain(itemPath, prefix: prefix) else { continue }
            let submenu = (v[7] as? [AXUIElement])?.first
            if let submenu, (IntrospectionService.copy(submenu, kAXRoleAttribute) as String?) == "AXMenu" {
                if !walk(menuOwner: item, path: itemPath, depth: depth + 1, into: &out) { return false }
                continue
            }
            let mark = (v[2] as? String).map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
            let shortcut = MenuShortcut.format(cmdChar: v[3] as? String, modifiers: (v[4] as? NSNumber)?.intValue,
                                               virtualKey: (v[5] as? NSNumber)?.intValue, glyph: (v[6] as? NSNumber)?.intValue)
            let entry = MenuEntry(path: itemPath, enabled: (v[1] as? Bool) ?? true, marked: mark, shortcut: shortcut)
            out.append(IntrospectionService.MenuHandle(element: item, entry: entry))
        }
        return true
    }
}
