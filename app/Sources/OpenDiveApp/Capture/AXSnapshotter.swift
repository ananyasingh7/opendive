// ABOUTME: Frontmost-app AXUIElement snapshot (SPEC §4.3): ≤45 ms budget, ≤120 interactive elements, 0..1000 bounds.
// ABOUTME: Redacts AXSecureTextField values, withholds blocklisted apps, and keeps live element handles for element_id targeting.

import AppKit
import ApplicationServices
import OpenDiveCore
import os

struct AXSnapshot {
    var frontmost: FrontmostAppInfo?
    var elements: [AXElementInfo]
    /// Quartz global rects of AXSecureTextField elements (used for pixel masking).
    var secureFieldRects: [CGRect]
    /// True if the frontmost app is blocklisted and its tree was withheld.
    var withheld: Bool
    var elapsedMs: Double
}

final class AXSnapshotter: @unchecked Sendable {
    /// SPEC §4.3 says 25 ms; live test: Calendar with a popover (68–75 elements) and Messages (23) ran out of time
    /// before reaching the compose/search/popover fields. 45 ms plus input-first ranking gets them reliably.
    static let budget: TimeInterval = 0.045
    static let maxElements = 120

    static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXLink", "AXMenuItem", "AXCheckBox",
        "AXPopUpButton", "AXTab", "AXStaticText", "AXRadioButton", "AXComboBox", "AXSearchField",
        "AXMenuButton", "AXSlider", "AXCell", "AXDisclosureTriangle", "AXSecureTextField",
        "AXDateField", "AXTimeField", "AXIncrementor", "AXSwitch", "AXToggle",
    ]
    /// Where the model types: always kept first.
    static let inputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSecureTextField", "AXDateField", "AXTimeField",
    ]
    static let controlRoles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXTab", "AXLink",
        "AXDisclosureTriangle", "AXSlider", "AXIncrementor", "AXSwitch", "AXToggle",
    ]
    /// Containers whose controls are what the user is looking at right now (event popover, save sheet, dialog).
    static let overlayRoles: Set<String> = ["AXPopover", "AXSheet"]
    static let overlaySubroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXFloatingWindow"]

    /// Lower ranks are kept first when there are more than `maxElements` candidates.
    static func rank(role: String, inOverlay: Bool) -> Int {
        let tier = inputRoles.contains(role) ? 0 : controlRoles.contains(role) ? 1 : 2
        return tier * 2 + (inOverlay ? 0 : 1)
    }

    private let log = Logger(subsystem: "com.opendive.app", category: "ax")
    private let queue = DispatchQueue(label: "com.opendive.ax", qos: .userInteractive)
    /// Live handles from the most recent snapshot: `e14` → element.
    private var handles: [String: AXUIElement] = [:]

    // MARK: Snapshot

    func snapshot(display: CoordinateMapper, blocklist: SensitiveAppBlocklist) -> AXSnapshot {
        let app = NSWorkspace.shared.frontmostApplication
        return queue.sync { snapshotLocked(app: app, mapper: display, blocklist: blocklist) }
    }

    private func snapshotLocked(app: NSRunningApplication?, mapper: CoordinateMapper, blocklist: SensitiveAppBlocklist) -> AXSnapshot {
        let start = CFAbsoluteTimeGetCurrent()
        handles.removeAll()
        guard let app else {
            return AXSnapshot(frontmost: nil, elements: [], secureFieldRects: [], withheld: false, elapsedMs: 0)
        }
        let name = app.localizedName ?? "Unknown"
        if blocklist.isBlocked(ownerName: name, bundleId: app.bundleIdentifier) {
            Flight.rec("ax", "withheld", ["app": .string(name), "reason": "sensitive_app_blocklist"])
            return AXSnapshot(frontmost: FrontmostAppInfo(name: name, bundleId: app.bundleIdentifier, windowTitle: nil),
                              elements: [], secureFieldRects: [], withheld: true, elapsedMs: 0)
        }
        guard AXIsProcessTrusted() else {
            Flight.rec("ax", "empty", ["app": .string(name), "reason": "accessibility_not_trusted"])
            return AXSnapshot(frontmost: FrontmostAppInfo(name: name, bundleId: app.bundleIdentifier, windowTitle: nil),
                              elements: [], secureFieldRects: [], withheld: false, elapsedMs: 0)
        }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.03)
        let focused: AXUIElement? = copy(appElement, kAXFocusedWindowAttribute) ?? copy(appElement, kAXMainWindowAttribute)
        let allWindows: [AXUIElement] = copy(appElement, kAXWindowsAttribute) ?? []
        let window = focused ?? allWindows.first
        let title: String? = window.flatMap { copy($0, kAXTitleAttribute) }
        let frontmost = FrontmostAppInfo(name: name, bundleId: app.bundleIdentifier, windowTitle: title)

        // Focused window first, then the app's other windows (Calendar's event popover and sheets can be separate
        // AX windows); elements outside the captured region are dropped by `normalizedBounds`.
        struct Pending { let element: AXUIElement; let inOverlay: Bool }
        struct Candidate { let rank: Int; let order: Int; let node: AXUIElement; let role: String; let isSecure: Bool
                           let frame: CGRect; let bounds: [Int]; let values: [AnyObject] }
        var roots: [AXUIElement] = window.map { [$0] } ?? [appElement]
        roots += allWindows.filter { candidate in !roots.contains { CFEqual($0, candidate) } }
        var queueOfNodes: [Pending] = roots.map { Pending(element: $0, inOverlay: false) }
        var candidates: [Candidate] = []
        var secureRects: [CGRect] = []
        var head = 0
        let deadline = start + Self.budget
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute,
                          kAXPlaceholderValueAttribute] as CFArray

        while head < queueOfNodes.count, CFAbsoluteTimeGetCurrent() < deadline {
            let pending = queueOfNodes[head]
            let node = pending.element
            head += 1
            // Per-element timeout: one hung element must not eat the whole budget (live test: `ax=0` at 20:04:48).
            AXUIElementSetMessagingTimeout(node, Float(max(0.005, min(0.02, deadline - CFAbsoluteTimeGetCurrent()))))
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(node, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
                  let values = valuesRef as? [AnyObject], values.count == 9 else { continue }

            let role = values[0] as? String ?? ""
            let subrole = values[1] as? String
            let isSecure = subrole == "AXSecureTextField" || role == "AXSecureTextField"
            let frame = Self.frame(position: values[5], size: values[6])
            let inOverlay = pending.inOverlay || Self.overlayRoles.contains(role) || subrole.map(Self.overlaySubroles.contains) == true

            if let frame, frame.width > 1, frame.height > 1 {
                if isSecure { secureRects.append(frame) }
                if Self.interactiveRoles.contains(role) || isSecure, let bounds = mapper.normalizedBounds(frame) {
                    let effectiveRole = isSecure ? "AXSecureTextField" : role
                    candidates.append(Candidate(rank: Self.rank(role: effectiveRole, inOverlay: inOverlay), order: candidates.count,
                                                node: node, role: effectiveRole, isSecure: isSecure, frame: frame,
                                                bounds: bounds, values: values))
                }
                // Skip subtrees laid out entirely outside the captured region (off-viewport calendar weeks, etc.).
                if role != "AXWindow", frame.intersection(mapper.displayBounds).isNull { continue }
            }
            if let children = values[7] as? [AXUIElement] {
                queueOfNodes.append(contentsOf: children.map { Pending(element: $0, inOverlay: inOverlay) })
            }
        }

        // Inputs first, then controls, then text/cells; within a tier, popover/sheet first. Ids keep traversal order.
        let kept = candidates.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
            .prefix(Self.maxElements)
            .sorted { $0.order < $1.order }
        var elements: [AXElementInfo] = []
        for candidate in kept {
            let id = "e\(elements.count + 1)"
            let values = candidate.values
            let rawValue = Self.text(values[4])
            let label = Self.text(values[2]) ?? Self.text(values[3]) ?? Self.text(values[8])
                ?? (candidate.role == "AXStaticText" ? rawValue : nil)
            let value: String? = candidate.isSecure ? "[SECURE_FIELD]" : (candidate.role == "AXStaticText" ? nil : rawValue)
            elements.append(AXElementInfo(id: id, role: candidate.role,
                                          label: label.map { Self.truncate($0) },
                                          value: value.map { Self.truncate($0) },
                                          bounds: candidate.bounds, secure: candidate.isSecure))
            handles[id] = candidate.node
        }
        if elements.isEmpty {
            log.notice("""
                AX snapshot empty: app=\(name, privacy: .public) window=\(window != nil, privacy: .public) \
                windows=\(allWindows.count, privacy: .public) visited=\(head, privacy: .public) candidates=\(candidates.count, privacy: .public)
                """)
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        if Flight.isOn {
            var roleCounts: [String: Int] = [:]
            for element in elements { roleCounts[element.role, default: 0] += 1 }
            let roles = roleCounts.mapValues { JSONValue.number(Double($0)) }
            Flight.rec("ax", "snapshot", [
                "app": .string(name), "bundle_id": .of(app.bundleIdentifier), "window_title": .of(title),
                "has_window": .bool(window != nil), "windows": .of(allWindows.count), "visited": .of(head),
                "queued": .of(queueOfNodes.count), "candidates": .of(candidates.count), "count": .of(elements.count),
                "elapsed_ms": .of(elapsed), "budget_ms": .of(Self.budget * 1000),
                "budget_exhausted": .bool(head < queueOfNodes.count), "capped": .bool(candidates.count > Self.maxElements),
                "region": Flight.rect(mapper.displayBounds), "secure_fields": .of(secureRects.count),
                "roles": .object(roles),
                "elements": .array(elements.map { e in
                    ["id": .string(e.id), "role": .string(e.role), "label": .of(e.label), "bounds": .array(e.bounds.map { .number(Double($0)) })]
                }),
            ])
        }
        if elapsed > Self.budget * 1000 * 1.5 {
            log.debug("AX snapshot over budget: \(elapsed, format: .fixed(precision: 1)) ms")
        }
        return AXSnapshot(frontmost: frontmost, elements: elements, secureFieldRects: secureRects, withheld: false, elapsedMs: elapsed)
    }

    // MARK: Live resolution

    /// Current Quartz global frame of a previously snapshotted element (re-read live so layout shifts are tolerated).
    func liveFrame(of id: String) -> CGRect? {
        queue.sync {
            guard let element = handles[id] else { return nil }
            let position: AnyObject? = copy(element, kAXPositionAttribute)
            let size: AnyObject? = copy(element, kAXSizeAttribute)
            return Self.frame(position: position, size: size)
        }
    }

    // MARK: Helpers

    private func copy<T>(_ element: AXUIElement, _ attribute: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var extent = CGSize.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              // swiftlint:disable:next force_cast
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }

    private static func text(_ value: AnyObject?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func truncate(_ s: String, limit: Int = 160) -> String {
        s.count > limit ? String(s.prefix(limit)) + "…" : s
    }
}
