import Foundation
@testable import SimRelayCore
import SimRelayWire
import Testing

@Suite struct WaitTests {
    let bench: Bench
    let phone: FakeLink
    let watch: FakeLink

    init() throws {
        bench = try Bench()
        phone = bench.connect(bench.hello(.phone))
        watch = bench.connect(bench.hello(.watch))
    }

    func wait(_ filter: WaitFilter, after: Int? = nil) -> Box {
        let box = Box()
        _ = bench.engine.wait(bench.domain(), after: after, filter: filter) { box.outcome = $0 }
        return box
    }

    final class Box {
        var outcome: WaitOutcome?
        var isSuccess: Bool { if case .success = outcome { return true }; return false }
        var isFailure: Bool { if case .failed = outcome { return true }; return false }
    }

    @Test func markSeparatesOldFromNew() {
        bench.message(phone, "m1", path: "/a")
        bench.frame(watch, .ack, "m1")
        #expect(wait(WaitFilter(path: "/a")).isSuccess)
        let mark = bench.engine.setMark(bench.domain())
        let box = wait(WaitFilter(path: "/a"))
        #expect(box.outcome == nil)
        bench.message(phone, "m2", path: "/a")
        bench.frame(watch, .ack, "m2")
        #expect(box.isSuccess)
        #expect(wait(WaitFilter(path: "/a"), after: mark - 1).isSuccess)
    }

    @Test func requestWaitsForReplyUnlessStageIsDelivered() {
        let replied = wait(WaitFilter(path: "/a")), delivered = wait(WaitFilter(path: "/a", stage: .delivered))
        bench.message(phone, "m1", path: "/a", reply: true)
        bench.frame(watch, .ack, "m1")
        #expect(delivered.isSuccess && replied.outcome == nil)
        bench.frame(watch, .reply, "m1")
        #expect(replied.isSuccess)
    }

    @Test func failsFastUnlessRetryIsAllowed() {
        bench.state(watch, false)
        let strict = wait(WaitFilter(path: "/a")), patient = wait(WaitFilter(path: "/a", allowRetry: true))
        bench.message(phone, "m1", path: "/a")
        #expect(strict.isFailure && patient.outcome == nil)
        bench.state(watch, true)
        bench.message(phone, "m2", path: "/a")
        bench.frame(watch, .ack, "m2")
        #expect(patient.isSuccess)
    }

    @Test func directionAndTypeFilter() {
        let box = wait(WaitFilter(path: "/a", type: .message, direction: .watchToPhone))
        bench.message(phone, "m1", path: "/a")
        bench.frame(watch, .ack, "m1")
        #expect(box.outcome == nil)
        bench.message(watch, "m2", path: "/a")
        bench.frame(phone, .ack, "m2")
        #expect(box.isSuccess)
    }

    @Test func rejectedClientEndsWaitAsEnvironmentProblem() {
        let box = wait(WaitFilter(path: "/a"))
        bench.connect(bench.hello(.watch, version: 99))
        guard case .environment = box.outcome else { Issue.record("expected environment outcome"); return }
    }
}

@Suite struct PairTests {
    @Test func deviceSetUsesOnlyActivePairs() throws {
        let plist: [String: Any] = ["DevicePairs": [
            "P1": ["companion": "PH", "gizmo": "W1", "active": false],
            "P2": ["companion": "PH", "gizmo": "W2", "active": true],
        ]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        #expect(PairTable.parseDeviceSet(data) == [DevicePair(id: "P2", phone: "PH", watch: "W2")])
    }

    @Test func unexpectedDeviceSetFormatIsRefused() throws {
        #expect(PairTable.parseDeviceSet(Data("junk".utf8)) == nil)
        let data = try PropertyListSerialization.data(fromPropertyList: ["DevicePairs": ["P": ["phone": "x"]]], format: .xml, options: 0)
        #expect(PairTable.parseDeviceSet(data) == nil)
    }

    @Test func simctlFallback() {
        let json = #"{"pairs":{"P1":{"watch":{"udid":"W"},"phone":{"udid":"PH"},"state":"(active, disconnected)"},"P2":{"watch":{"udid":"X"},"phone":{"udid":"Y"},"state":"(inactive)"}}}"#
        #expect(PairTable.parseSimctl(Data(json.utf8)) == [DevicePair(id: "P1", phone: "PH", watch: "W")])
    }

    @Test func runningApps() {
        let text = "PID\tStatus\tLabel\n12\t0\tUIKitApplication:com.demo[a1][rb-legacy]\n-\t0\tUIKitApplication:com.dead[b2]\n9\t0\tcom.apple.x\n"
        #expect(Simctl.parseRunningApps(text) == ["com.demo"])
    }

    @Test func requestGuard() {
        let rules = RequestGuard(port: 1, token: "T")
        func check(_ path: String, _ headers: [String: String]) -> Bool {
            rules.rejection(for: HTTPRequest(method: "GET", path: path, query: [:], headers: headers)) == nil
        }
        #expect(check("/", ["host": "localhost:1"]))
        #expect(check("/api/status", ["host": "[::1]:1", "x-sim-relay-client": "cli"]))
        #expect(check("/api/status", ["host": "localhost:1", "origin": "http://localhost:1", "x-sim-relay-token": "T"]))
        #expect(!check("/api/status", ["host": "localhost:1"]))
        #expect(!check("/api/status", ["host": "localhost:1", "x-sim-relay-token": "bad"]))
        #expect(!check("/", ["host": "evil.test"]))
        #expect(!check("/api/status", ["host": "localhost:1", "origin": "http://evil.test", "x-sim-relay-client": "cli"]))
    }
}
