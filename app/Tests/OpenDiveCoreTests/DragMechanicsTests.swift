// ABOUTME: Round 2 hill-climb: handle-grade drag sequence (hover → down+hold → dragged with deltas → settle → up) shared by
// ABOUTME: mouse_drag and mouse_path, and launch-argument settings parsing (`-ttsEnabled NO` arrives as a string).

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

final class DragMechanicsTests: XCTestCase {
    enum Step: Equatable {
        case event(MousePathDriver.Event)
        case sleep(TimeInterval)
    }

    func record(start: CGPoint, samples: [CGPoint], modifiers: [String] = [], interval: TimeInterval = 0.01,
                timing: DragTiming = .handle) throws -> [Step] {
        var steps: [Step] = []
        try MousePathDriver.run(start: start, samples: samples, modifiers: modifiers, interval: interval, timing: timing,
                                post: { steps.append(.event($0)) }, checkAbort: {}, sleep: { steps.append(.sleep($0)) },
                                cursor: { samples.last ?? start })
        return steps
    }

    /// Freeform diagonal-line drag 1 (the one that moved the endpoint): (4210.4, 656.2) → (4210.4, 800.5).
    func testExactHandleDragSequence() throws {
        let start = CGPoint(x: 4210.4, y: 656.2), end = CGPoint(x: 4210.4, y: 800.5)
        let samples = MousePathPlan.samples([start, end], duration: 0.024, interval: 0.008)
        XCTAssertEqual(samples.count, 3)
        let steps = try record(start: start, samples: samples, interval: 0.008)
        XCTAssertEqual(steps, [
            .event(.moved(start, [])), .sleep(0.04),                                   // hover: handle hit-testing
            .event(.mouseDown(start, [])), .sleep(0.07),                               // hold: drag, not click
            .event(.dragged(samples[0], delta: CGVector(dx: 0, dy: 48), [])), .sleep(0.008),
            .event(.dragged(samples[1], delta: CGVector(dx: 0, dy: 48), [])), .sleep(0.008),
            .event(.dragged(samples[2], delta: CGVector(dx: 0, dy: 48), [])), .sleep(0.008),
            .sleep(0.035),                                                             // settle: commit the transform
            .event(.mouseUp(end, [])),
        ])
    }

    func testDeltasNeverDriftFromTheAbsolutePath() throws {
        let start = CGPoint(x: 10.4, y: 20.6)
        let samples = (1...37).map { CGPoint(x: 10.4 + Double($0) * 3.3, y: 20.6 - Double($0) * 1.7) }
        let deltas = try record(start: start, samples: samples).compactMap { step -> CGVector? in
            if case .event(.dragged(_, let d, _)) = step { return d }
            return nil
        }
        let sumX = deltas.reduce(0) { $0 + $1.dx }, sumY = deltas.reduce(0) { $0 + $1.dy }
        XCTAssertEqual(sumX, (samples.last!.x - start.x).rounded(), accuracy: 1)
        XCTAssertEqual(sumY, (samples.last!.y - start.y).rounded(), accuracy: 1)
        XCTAssertTrue(deltas.allSatisfy { $0.dx == $0.dx.rounded() && $0.dy == $0.dy.rounded() }, "integer deltas")
    }

    func testModifiersWrapTheWholeGestureAndTimingCanBeOff() throws {
        let a = CGPoint(x: 0, y: 0), b = CGPoint(x: 10, y: 0)
        let steps = try record(start: a, samples: [b], modifiers: ["shift"], timing: .none)
        XCTAssertEqual(steps, [.event(.keyDown(56, [.shift])), .event(.moved(a, [.shift])), .event(.mouseDown(a, [.shift])),
                               .event(.dragged(b, delta: CGVector(dx: 10, dy: 0), [.shift])), .sleep(0.01),
                               .event(.mouseUp(b, [.shift])), .event(.keyUp(56, []))])
        XCTAssertEqual(DragTiming.handle.hover + DragTiming.handle.hold + DragTiming.handle.settle, 0.145, accuracy: 1e-9,
                       "the whole cost per drag; clicks never pay it")
    }

    func testTakeoverDuringHoldReleasesTheButton() {
        var events: [MousePathDriver.Event] = []
        var checks = 0
        XCTAssertThrowsError(try MousePathDriver.run(
            start: .zero, samples: [CGPoint(x: 5, y: 5)], modifiers: [], interval: 0,
            post: { events.append($0) }, checkAbort: { checks += 1; if checks == 3 { throw CancellationError() } },
            sleep: { _ in }, cursor: { CGPoint(x: 1, y: 1) }))
        XCTAssertEqual(events, [.moved(.zero, []), .mouseDown(.zero, []), .mouseUp(CGPoint(x: 1, y: 1), [])])
    }
}

final class LaunchArgumentSettingsTests: XCTestCase {
    func testStringsFromTheArgumentDomainParse() {
        for (raw, expected) in [("NO", false), ("YES", true), ("no", false), ("true", true), ("0", false), ("1", true), (" Off ", false)] {
            XCTAssertEqual(DefaultsValue.bool(raw, default: !expected), expected, raw)
        }
        XCTAssertTrue(DefaultsValue.bool("maybe", default: true), "unparseable keeps the default")
        XCTAssertFalse(DefaultsValue.bool(nil, default: false))
        XCTAssertTrue(DefaultsValue.bool(true as NSNumber, default: false))
        XCTAssertEqual(DefaultsValue.double("2.5", default: -1), 2.5)
        XCTAssertEqual(DefaultsValue.double("x", default: -1), -1)
        XCTAssertEqual(DefaultsValue.double(5 as NSNumber, default: -1), 5)
    }

    /// `-ttsEnabled NO -pttEnabled YES` store strings, exactly like this suite does; `as? Bool` used to drop them.
    func testUserDefaultsStringValuesAreHonoured() throws {
        let suite = "com.opendive.tests.launchargs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("NO", forKey: "ttsEnabled")
        defaults.set("YES", forKey: "pttEnabled")
        XCTAssertNil(defaults.object(forKey: "ttsEnabled") as? Bool, "the old read: silently ignored")
        XCTAssertFalse(DefaultsValue.bool(defaults, "ttsEnabled", default: true))
        XCTAssertTrue(DefaultsValue.bool(defaults, "pttEnabled", default: false))
        XCTAssertTrue(DefaultsValue.bool(defaults, "unset", default: true))
        defaults.set(false, forKey: "plistBool")
        XCTAssertFalse(DefaultsValue.bool(defaults, "plistBool", default: true), "real plist booleans still work")
    }
}
