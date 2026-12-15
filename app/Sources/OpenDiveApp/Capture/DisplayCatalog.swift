// ABOUTME: Enumerates connected displays (id, name, Quartz bounds, scale) for the multi-monitor picker.
// ABOUTME: Default capture target is the display under the mouse cursor (SPEC §4.1).

import AppKit
import OpenDiveCore

struct DisplayInfo: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    /// Quartz global bounds (top-left origin) in points.
    let quartzBounds: CGRect
    /// Cocoa global frame (bottom-left origin) in points.
    let cocoaFrame: CGRect
    let scale: CGFloat

    var descriptor: DisplayDescriptor {
        DisplayDescriptor(id: id, name: name, width: Int(quartzBounds.width), height: Int(quartzBounds.height), scale: Double(scale))
    }

    var mapper: CoordinateMapper { CoordinateMapper(displayBounds: quartzBounds) }
}

enum DisplayCatalog {
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    @MainActor
    static func all() -> [DisplayInfo] {
        NSScreen.screens.compactMap { screen in
            guard let id = displayID(of: screen) else { return nil }
            return DisplayInfo(id: id, name: screen.localizedName, quartzBounds: CGDisplayBounds(id),
                               cocoaFrame: screen.frame, scale: screen.backingScaleFactor)
        }
    }

    @MainActor
    static func display(id: CGDirectDisplayID) -> DisplayInfo? {
        all().first { $0.id == id }
    }

    @MainActor
    static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID(of: $0) == id }
    }

    /// The display containing the mouse, else the main display.
    @MainActor
    static func defaultDisplay() -> DisplayInfo? {
        let mouse = NSEvent.mouseLocation
        let displays = all()
        return displays.first { $0.cocoaFrame.contains(mouse) } ?? displays.first { $0.id == CGMainDisplayID() } ?? displays.first
    }

    /// Display whose bounds share the largest area with `rect` (Quartz global).
    @MainActor
    static func displayID(containing rect: CGRect, in displays: [DisplayInfo]) -> CGDirectDisplayID? {
        CaptureViewport.bestDisplayIndex(for: rect, displays: displays.map(\.quartzBounds)).map { displays[$0].id }
    }

    /// The frontmost app's main window (`bounds`: the largest standard window on its display, never a popover) and
    /// the popovers/sheets next to it (`attached`), via `CaptureViewport.anchorWindows`. Excludes OpenDive itself.
    @MainActor
    static func frontmostWindow() -> (owner: String, pid: pid_t, bounds: CGRect, attached: [CGRect])? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let windows: [CGRect] = list.compactMap { info in // front-to-back order
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == app.processIdentifier,
                  (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            return bounds
        }
        guard let split = CaptureViewport.anchorWindows(windows, displays: all().map(\.quartzBounds)) else { return nil }
        return (app.localizedName ?? "?", app.processIdentifier, split.anchor, split.attached)
    }
}
