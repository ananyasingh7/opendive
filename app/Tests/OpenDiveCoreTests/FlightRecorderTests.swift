// ABOUTME: Tests for the local flight recorder: JSONL lines + latest symlink + permissions, secret redaction,
// ABOUTME: pruning to N files, disabled = no writes, and full action payload serialization. Uses a temp dir only.

import Foundation
import XCTest
@testable import OpenDiveCore

final class FlightRecorderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-fr-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func lines(_ recorder: FlightRecorder) throws -> [[String: Any]] {
        recorder.flush()
        let url = try XCTUnwrap(recorder.currentFileURL)
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    func testDefaultRootHonoursEnvironment() {
        XCTAssertEqual(FlightRecorder.defaultRoot(environment: ["OPENDIVE_LOG_DIR": "/tmp/x"]).path, "/tmp/x")
        XCTAssertTrue(FlightRecorder.defaultRoot(environment: [:]).path.hasSuffix(".local/share/opendive/logs"))
    }

    func testWritesJSONLinesWithSymlinkAndPrivatePermissions() throws {
        let recorder = FlightRecorder(rootDirectory: root, pid: 4242, startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        recorder.record("app", "launch", ["version": .string("1.0")])
        recorder.record("state", "transition", ["from": .string("idle"), "to": .string("listening")])
        let parsed = try lines(recorder)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0]["cat"] as? String, "app")
        XCTAssertEqual(parsed[0]["event"] as? String, "launch")
        XCTAssertEqual((parsed[0]["data"] as? [String: Any])?["version"] as? String, "1.0")
        XCTAssertEqual(parsed[1]["seq"] as? Int, 2)
        XCTAssertNotNil(parsed[0]["ts"] as? String)

        let file = try XCTUnwrap(recorder.currentFileURL)
        XCTAssertEqual(file.deletingLastPathComponent().lastPathComponent, "app")
        XCTAssertTrue(file.lastPathComponent.hasSuffix("_pid4242.jsonl"))
        let fm = FileManager.default
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: recorder.latestLink.path), "app/\(file.lastPathComponent)")
        XCTAssertEqual(try String(contentsOf: recorder.latestLink, encoding: .utf8).split(separator: "\n").count, 2)
        let filePerms = try XCTUnwrap(fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        let dirPerms = try XCTUnwrap(fm.attributesOfItem(atPath: recorder.appDirectory.path)[.posixPermissions] as? Int)
        XCTAssertEqual(filePerms & 0o777, 0o600)
        XCTAssertEqual(dirPerms & 0o777, 0o700)
    }

    func testSecretsAreRedactedAtAnyDepth() throws {
        let recorder = FlightRecorder(rootDirectory: root)
        let config = SessionConfigUpdatePayload(model: "m", openrouterApiKey: "sk-or-v1-SECRET", localTextLog: true)
        recorder.record("ipc", "send", payload: config, extra: ["token": .string("bearer-SECRET"),
                                                                  "nested": .array([.object(["Authorization": .string("Bearer SECRET")])])])
        recorder.flush()
        let raw = try String(contentsOf: XCTUnwrap(recorder.currentFileURL), encoding: .utf8)
        XCTAssertFalse(raw.contains("SECRET"), raw)
        XCTAssertTrue(raw.contains("\"openrouter_api_key\":\"<redacted>\""))
        XCTAssertTrue(raw.contains("\"token\":\"<redacted>\""))
        XCTAssertTrue(raw.contains("\"local_text_log\":true"))
        // Non-secret look-alikes survive.
        XCTAssertEqual(FlightRecorder.redact(.object(["token_count": .number(3)])), .object(["token_count": .number(3)]))
    }

    func testPruneKeepsNewestFiles() throws {
        let app = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        for i in 0..<30 {
            let name = String(format: "202612%02d_120000_pid%d.jsonl", i + 1, 100 + i)
            FileManager.default.createFile(atPath: app.appendingPathComponent(name).path, contents: Data("{}\n".utf8))
        }
        // Opening a new log (a newer name) prunes to 25 total including itself.
        let recorder = FlightRecorder(rootDirectory: root, keepFiles: 25, pid: 999,
                                      startedAt: DateComponents(calendar: .current, year: 2027, month: 1, day: 1).date ?? Date())
        recorder.record("app", "launch")
        recorder.flush()
        let remaining = try FileManager.default.contentsOfDirectory(atPath: app.path).sorted()
        XCTAssertEqual(remaining.count, 25)
        XCTAssertFalse(remaining.contains("20261201_120000_pid100.jsonl"), "oldest pruned")
        XCTAssertTrue(remaining.contains(try XCTUnwrap(recorder.currentFileURL).lastPathComponent), "current kept")
    }

    func testDisabledRecorderWritesNothing() throws {
        let recorder = FlightRecorder(rootDirectory: root, enabled: false)
        recorder.record("app", "launch")
        recorder.flush()
        XCTAssertNil(recorder.currentFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))

        recorder.isEnabled = true
        recorder.record("app", "one")
        recorder.isEnabled = false
        recorder.record("app", "two")
        XCTAssertEqual(try lines(recorder).map { $0["event"] as? String }, ["one"])
    }

    func testFullActionPayloadSerialization() throws {
        let recorder = FlightRecorder(rootDirectory: root)
        let batch = ActionExecutePayload(batchId: "b1", speed: .normal, stopOnUiChange: true, actions: [
            ActionSpec(actionId: "a1", tool: .typeText, args: ActionArgs(text: "Dinner with Sam 7pm", submit: true)),
            ActionSpec(actionId: "a2", tool: .keyPress, args: ActionArgs(keys: ["cmd", "n"])),
            ActionSpec(actionId: "a3", tool: .mouseClick, args: ActionArgs(x: 412, y: 377, clicks: 2)),
        ])
        recorder.record("action", "execute", payload: batch, extra: ["capture_region": .array([.number(2459), .number(-189)])])
        let data = try XCTUnwrap(try lines(recorder).first?["data"] as? [String: Any])
        let payload = try XCTUnwrap(data["payload"] as? [String: Any])
        XCTAssertEqual(payload["batch_id"] as? String, "b1")
        let actions = try XCTUnwrap(payload["actions"] as? [[String: Any]])
        XCTAssertEqual(actions.count, 3)
        let typeArgs = try XCTUnwrap(actions[0]["args"] as? [String: Any])
        XCTAssertEqual(typeArgs["text"] as? String, "Dinner with Sam 7pm", "full type_text text")
        XCTAssertEqual(typeArgs["submit"] as? Bool, true)
        XCTAssertEqual((actions[1]["args"] as? [String: Any])?["keys"] as? [String], ["cmd", "n"])
        XCTAssertEqual((actions[2]["args"] as? [String: Any])?["x"] as? Double, 412)
        XCTAssertEqual(data["capture_region"] as? [Double], [2459, -189])
    }

    func testClearRemovesEverythingAndKeepsRecording() throws {
        let recorder = FlightRecorder(rootDirectory: root)
        recorder.record("app", "before")
        recorder.flush()
        let daemonFile = root.appendingPathComponent("daemon.jsonl")
        FileManager.default.createFile(atPath: daemonFile.path, contents: Data(repeating: 0x41, count: 4096))
        XCTAssertGreaterThan(recorder.directorySize(), 4000)
        recorder.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: daemonFile.path))
        XCTAssertEqual(try lines(recorder).map { $0["event"] as? String }, ["cleared"])
    }

    func testRecordingNeverBlocksTheCaller() {
        let recorder = FlightRecorder(rootDirectory: root)
        let start = Date()
        for i in 0..<5000 { recorder.record("audio", "milestone", ["i": .number(Double(i))]) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        recorder.flush()
    }
}
