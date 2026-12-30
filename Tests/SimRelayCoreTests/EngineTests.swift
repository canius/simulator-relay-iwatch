import Foundation
@testable import SimRelayCore
import SimRelayWire
import Testing

@Suite struct EngineTests {
    let bench: Bench
    init() throws { bench = try Bench() }

    @Test func messageIsDeliveredOnlyAfterAck() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(phone, "m1")
        #expect(watch.last(.message)?.header.deadline == bench.scheduler.now + 2)
        #expect(phone.last(.result) == nil)
        #expect(bench.event().status == .pending)
        bench.frame(watch, .ack, "m1")
        #expect(phone.last(.result)?.header.code == nil)
        #expect(phone.all(.result).count == 1)
        #expect(bench.event().status == .delivered)
    }

    @Test func replyReachesSender() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(watch, "m1", reply: true)
        bench.frame(phone, .ack, "m1")
        #expect(bench.event().status == .delivered)
        bench.frame(phone, .reply, "m1", Data("yes".utf8))
        #expect(watch.last(.reply)?.payload == Data("yes".utf8))
        #expect(bench.event().status == .replied)
    }

    @Test func phoneToOfflineWatchFailsImmediately() {
        let phone = bench.connect(bench.hello(.phone))
        bench.message(phone, "m1")
        #expect(phone.last(.result)?.header.code == RelayErrorCode.notReachable)
        #expect(bench.event().status == .failed)
    }

    @Test func reachabilityFollowsWatchForeground() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        #expect(phone.last(.peer)?.header.reachable == true)
        bench.state(watch, false)
        #expect(phone.last(.peer)?.header.reachable == false)
        bench.message(phone, "m1")
        #expect(phone.last(.result)?.header.code == RelayErrorCode.notReachable)
        #expect(watch.all(.message).isEmpty)
    }

    @Test func frozenPeerTimesOutAndBecomesUnreachable() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(phone, "m1")
        bench.scheduler.advance(2.3)
        #expect(phone.last(.result)?.header.code == RelayErrorCode.deliveryFailed)
        #expect(phone.last(.peer)?.header.reachable == false)
        bench.frame(watch, .ack, "m1")
        #expect(phone.all(.result).count == 1)
        #expect(phone.last(.peer)?.header.reachable == true)
    }

    @Test func debuggerExtendsAckTimeout() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch, debugger: true))
        bench.message(phone, "m1")
        bench.scheduler.advance(30)
        #expect(phone.last(.result) == nil)
        bench.frame(watch, .ack, "m1")
        #expect(phone.last(.result)?.header.code == nil)
    }

    @Test func debuggerAttachedAfterConnectingExtendsAckTimeout() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch, pid: 42))
        bench.traced = [42]
        bench.message(phone, "m1")
        bench.scheduler.advance(30)
        #expect(phone.last(.result) == nil)
        bench.frame(watch, .ack, "m1")
        #expect(phone.last(.result)?.header.code == nil)
        bench.traced = []
        bench.message(phone, "m2")
        bench.scheduler.advance(2.3)
        #expect(phone.last(.result)?.header.code == RelayErrorCode.deliveryFailed)
    }

    @Test func expiredMessageKeepsResumedWatchReachable() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(phone, "m1")
        bench.scheduler.advance(2.1)
        bench.expired(watch, "m1")
        #expect(phone.last(.result)?.header.code == RelayErrorCode.deliveryFailed)
        bench.scheduler.advance(1)
        #expect(phone.all(.result).count == 1 && phone.last(.peer)?.header.reachable == true)
        bench.message(phone, "m2")
        bench.scheduler.advance(2.3)
        #expect(phone.last(.peer)?.header.reachable == false)
        bench.expired(watch, "m2")
        #expect(phone.all(.result).count == 2 && phone.last(.peer)?.header.reachable == true)
    }

    @Test func expiredMessageIsSentAgainToResumedPhone() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch)), wake = FakeWake()
        bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", handle: wake)
        bench.message(watch, "m1")
        bench.scheduler.advance(2.1)
        bench.expired(phone, "m1")
        #expect(phone.all(.message).count == 2 && !wake.fired)
        bench.message(watch, "m2")
        bench.scheduler.advance(2.3)
        #expect(wake.fired)
        let sent = phone.all(.message).count
        bench.expired(phone, "m2")
        #expect(phone.all(.message).filter { $0.header.id == "m2" }.count == 2 && phone.all(.message).count > sent)
    }

    @Test func backgroundLeaseExpires() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.state(watch, true, lease: 2.5)
        bench.scheduler.advance(2)
        #expect(phone.last(.peer)?.header.reachable == true)
        bench.scheduler.advance(1)
        #expect(phone.last(.peer)?.header.reachable == false)
    }

    @Test func pendingReplyFailsWhenPeerDisconnects() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(phone, "m1", reply: true)
        bench.frame(watch, .ack, "m1")
        bench.engine.detach(watch)
        #expect(phone.last(.result)?.header.code == RelayErrorCode.messageReplyFailed)
    }

    @Test func missingReplyTimesOut() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.message(phone, "m1", reply: true)
        bench.frame(watch, .ack, "m1")
        bench.scheduler.advance(61)
        #expect(phone.last(.result)?.header.code == RelayErrorCode.messageReplyTimedOut)
    }

    @Test func wakeDeliversPendingMessagesInOrder() {
        let watch = bench.connect(bench.hello(.watch))
        #expect(watch.last(.welcome)?.header.reachable == false)
        let wakes = [FakeWake(), FakeWake()]
        for (index, wake) in wakes.enumerated() { bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "\(index)", handle: wake) }
        #expect(watch.last(.peer)?.header.reachable == true)
        bench.message(watch, "m1")
        bench.message(watch, "m2")
        #expect(wakes[0].fired && !wakes[1].fired)
        let phone = bench.connect(bench.hello(.phone))
        #expect(phone.all(.message).map(\.header.id) == ["m1", "m2"])
    }

    @Test func newerWakeRequestReplacesStaleOnes() {
        func add(_ stamp: Int64) -> FakeWake {
            let wake = FakeWake()
            bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", stamp: stamp, handle: wake)
            return wake
        }
        let watch = bench.connect(bench.hello(.watch))
        let first = add(100), retried = add(100), second = add(200), late = add(100)
        #expect(!first.discarded && retried.discarded && !second.discarded && late.discarded)
        bench.message(watch, "m1")
        #expect(second.fired && !late.fired)
        #expect(add(100).discarded)
    }

    @Test func foregroundPhoneLearnsHeldWakeSlots() {
        for slot in ["0", "3"] { bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: slot, handle: FakeWake()) }
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        #expect(phone.all(.peer).contains { $0.header.heldSlots == ["0", "3"] })
        #expect(!watch.all(.peer).contains { $0.header.heldSlots != nil })
    }

    @Test func frozenPhoneIsWokenAfterAckTimeout() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch)), wake = FakeWake()
        bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", handle: wake)
        bench.message(watch, "m1")
        bench.scheduler.advance(2.3)
        #expect(wake.fired && watch.last(.result) == nil)
        bench.state(phone, true, lease: 2.5)
        #expect(phone.all(.message).count == 2)
        bench.frame(phone, .ack, "m1")
        #expect(watch.last(.result)?.header.code == nil && watch.all(.result).count == 1)
    }

    @Test func wakeTimeoutFailsMessage() {
        let watch = bench.connect(bench.hello(.watch))
        bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", handle: FakeWake())
        bench.message(watch, "m1")
        bench.scheduler.advance(10.1)
        #expect(watch.last(.result)?.header.code == RelayErrorCode.deliveryFailed)
        #expect(watch.last(.peer)?.header.reachable == false)
    }

    @Test func droppedOrDisabledWakeIsNotReachable() {
        let watch = bench.connect(bench.hello(.watch)), wake = FakeWake()
        bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", handle: wake)
        bench.engine.setAutoWake(bench.domain(), false)
        #expect(watch.last(.peer)?.header.reachable == false)
        bench.engine.setAutoWake(bench.domain(), true)
        #expect(watch.last(.peer)?.header.reachable == true)
        bench.engine.removeWake(wake)
        #expect(watch.last(.peer)?.header.reachable == false)
    }

    @Test func contextKeepsOnlyLatestAndSyncsOnHello() {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .context, "c1", Data("one".utf8))
        bench.frame(phone, .context, "c2", Data("two".utf8))
        let watch = bench.connect(bench.hello(.watch))
        let welcome = WelcomeState.decode(watch.last(.welcome)!.payload)
        #expect(welcome?.receivedContext == Data("two".utf8))
        #expect(watch.all(.context).map(\.header.id) == ["c2"])
        bench.frame(watch, .ack, "c2")
        #expect(bench.engine.events(in: bench.domain()).map(\.status) == [.superseded, .delivered])
        let again = bench.connect(bench.hello(.watch))
        #expect(again.all(.context).isEmpty)
        #expect(WelcomeState.decode(again.last(.welcome)!.payload)?.receivedContext == Data("two".utf8))
    }

    @Test func userInfoIsFifoAndSurvivesRelayRestart() throws {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.frame(phone, .userInfo, "u2", Data("2".utf8))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        #expect(phone.all(.accepted).count == 3)
        try bench.restart()
        let phone2 = bench.connect(bench.hello(.phone))
        #expect(phone2.all(.outstanding).map(\.header.id) == ["u1", "u2"])
        let watch = bench.connect(bench.hello(.watch))
        #expect(watch.all(.userInfo).map(\.header.id) == ["u1"])
        bench.frame(watch, .ack, "u1")
        #expect(watch.all(.userInfo).map(\.payload) == [Data("1".utf8), Data("2".utf8)])
        #expect(phone2.all(.finished).map(\.header.id) == ["u1"])
    }

    @Test func unackedUserInfoIsResentAfterReconnect() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.engine.detach(watch)
        let again = bench.connect(bench.hello(.watch))
        #expect(again.all(.userInfo).map(\.header.id) == ["u1"])
    }

    @Test func completionReachesSenderThatWasOffline() {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.engine.detach(phone)
        let watch = bench.connect(bench.hello(.watch))
        bench.frame(watch, .ack, "u1")
        let again = bench.connect(bench.hello(.phone))
        #expect(again.last(.finished)?.header.id == "u1")
        bench.frame(again, .finishedAck, "u1")
        #expect(bench.connect(bench.hello(.phone)).all(.finished).isEmpty)
    }

    @Test func expiredTransfersFail() {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.scheduler.advance(6 * 3600 + 120)
        #expect(phone.last(.finished)?.header.code == RelayErrorCode.transferTimedOut)
        #expect(bench.connect(bench.hello(.watch)).all(.userInfo).isEmpty)
    }

    @Test func fileIsSpooledAndStreamed() {
        let phone = bench.connect(bench.hello(.phone))
        let content = Data((0 ..< 700_000).map { UInt8(truncatingIfNeeded: $0) })
        bench.engine.receive(Frame(FrameHeader(.fileBegin, id: "f1").with { $0.name = "a.bin"; $0.size = Int64(content.count) }, Data("meta".utf8)), from: phone)
        for start in stride(from: 0, to: content.count, by: 262_144) {
            bench.frame(phone, .fileChunk, "f1", content.subdata(in: start ..< min(start + 262_144, content.count)))
        }
        bench.frame(phone, .fileEnd, "f1")
        #expect(phone.last(.accepted)?.header.id == "f1")
        let watch = bench.connect(bench.hello(.watch))
        bench.scheduler.advance(0.1)
        #expect(watch.last(.fileBegin)?.payload == Data("meta".utf8))
        #expect(watch.all(.fileChunk).reduce(Data()) { $0 + $1.payload } == content)
        #expect(watch.last(.fileEnd) != nil)
        bench.frame(watch, .ack, "f1")
        #expect(phone.last(.finished)?.header.id == "f1")
        #expect(!FileManager.default.fileExists(atPath: bench.directory.appendingPathComponent("spool/f1.file").path))
    }

    @Test func cancelledTransferIsNotDelivered() {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.frame(phone, .cancel, "u1")
        #expect(bench.connect(bench.hello(.watch)).all(.userInfo).isEmpty)
        #expect(bench.event().status == .cancelled)
    }

    @Test func reinstallClearsQueues() {
        let phone = bench.connect(bench.hello(.phone))
        bench.connect(bench.hello(.watch), active: false)
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        #expect(bench.connect(bench.hello(.watch, install: "install-2")).all(.userInfo).isEmpty)
    }

    @Test func newInstanceKicksOldConnection() {
        let old = bench.connect(bench.hello(.watch)), phone = bench.connect(bench.hello(.phone))
        let new = bench.connect(bench.hello(.watch))
        #expect(old.closed && old.last(.kicked) != nil)
        bench.message(phone, "m1")
        #expect(old.all(.message).isEmpty && new.all(.message).count == 1)
        bench.engine.detach(old)
        #expect(bench.engine.isAvailable(bench.domain(), .watch))
    }

    @Test func domainsAreIsolated() {
        let phoneA = bench.connect(bench.hello(.phone)), phoneB = bench.connect(bench.hello(.phone, pair: pairB))
        let watchA = bench.connect(bench.hello(.watch)), watchB = bench.connect(bench.hello(.watch, pair: pairB))
        let otherApp = bench.connect(bench.hello(.watch, app: "com.other"))
        bench.message(phoneA, "m1")
        #expect(watchA.all(.message).count == 1)
        #expect(watchB.all(.message).isEmpty && otherApp.all(.message).isEmpty)
        bench.engine.setSimulation(bench.domain(), .offline)
        _ = bench.engine.reset(bench.domain())
        let mark = bench.engine.setMark(bench.domain())
        #expect(mark > 0 && bench.domain(pairB).mark == 0)
        bench.engine.setSimulation(bench.domain(), .offline)
        bench.message(phoneB, "m2")
        #expect(watchB.all(.message).count == 1)
        #expect(watchB.all(.reset).isEmpty)
    }

    @Test func simulationOfflineAndDelay() {
        let phone = bench.connect(bench.hello(.phone)), watch = bench.connect(bench.hello(.watch))
        bench.engine.setSimulation(bench.domain(), .offline)
        #expect(phone.last(.peer)?.header.reachable == false && watch.last(.peer)?.header.reachable == false)
        bench.message(phone, "m1")
        #expect(phone.last(.result)?.header.code == RelayErrorCode.notReachable)
        bench.engine.setSimulation(bench.domain(), .delay(milliseconds: 500))
        bench.message(phone, "m2")
        bench.scheduler.advance(0.4)
        #expect(watch.all(.message).isEmpty)
        bench.scheduler.advance(0.2)
        #expect(watch.all(.message).count == 1)
    }

    @Test func resetClearsEverything() {
        let phone = bench.connect(bench.hello(.phone))
        bench.frame(phone, .context, "c1", Data("one".utf8))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        let mark = bench.engine.reset(bench.domain())
        #expect(mark == bench.engine.lastSeq)
        #expect(phone.last(.reset) != nil)
        let watch = bench.connect(bench.hello(.watch))
        #expect(watch.all(.userInfo).isEmpty && watch.all(.context).isEmpty)
        #expect(WelcomeState.decode(watch.last(.welcome)!.payload)?.receivedContext == nil)
    }

    @Test func deleteForgetsOnlyUnusedDomain() throws {
        let phone = bench.connect(bench.hello(.phone))
        bench.connect(bench.hello(.phone, app: "com.other"))
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        #expect(!bench.engine.delete(bench.domain()))
        #expect(bench.domain().phone.items.count == 1 && !phone.closed)

        bench.engine.detach(phone)
        let wake = FakeWake()
        bench.engine.addWake(udid: "PHONE-A", bundleId: "com.demo", slot: "0", handle: wake)
        #expect(!bench.engine.delete(bench.domain()))
        bench.engine.removeWake(wake)

        var outcome: WaitOutcome?
        _ = bench.engine.wait(bench.domain(), after: nil, filter: WaitFilter(path: "/a")) { outcome = $0 }
        #expect(bench.engine.delete(bench.domain()))
        if case .environment = outcome {} else { Issue.record("expected environment outcome") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.directory.appendingPathComponent("spool").path).isEmpty)
        try bench.restart()
        #expect(Array(bench.engine.domains.keys) == ["PAIR-A/com.other"])
        #expect(bench.connect(bench.hello(.watch)).all(.userInfo).isEmpty)
    }

    @Test func versionMismatchAndTestClonesAreRejected() {
        let old = bench.connect(bench.hello(.phone, version: 99))
        #expect(old.closed && old.last(.reject) != nil && old.last(.welcome) == nil)
        #expect(bench.engine.rejected.count == 1)
        bench.connect(bench.hello(.phone))
        #expect(bench.engine.rejected.isEmpty)
        #expect(bench.connect(bench.hello(.phone, udid: "CLONE-1")).last(.reject)?.header.text?.contains("parallel testing") == true)
    }

    @Test func rejectionExpiresWithItsProcess() {
        bench.connect(bench.hello(.phone, version: 99, pid: 7))
        #expect(bench.engine.rejected.count == 1)
        bench.dead = [7]
        #expect(bench.engine.rejected.isEmpty)
    }

    @Test func pairedTestCloneIsServedAndForgottenAfterwards() {
        bench.table.pairs.append(DevicePair(id: "PAIR-CLONE", phone: "CLONE-P", watch: "CLONE-W"))
        let phone = bench.connect(bench.hello(.phone, udid: "CLONE-P")), watch = bench.connect(bench.hello(.watch, udid: "CLONE-W"))
        bench.message(phone, "m1")
        #expect(watch.all(.message).count == 1 && bench.engine.domains["PAIR-CLONE/com.demo"] != nil)
        bench.frame(phone, .userInfo, "u1", Data("1".utf8))
        bench.table.pairs.removeAll { $0.id == "PAIR-CLONE" }
        bench.engine.pairsChanged()
        #expect(phone.closed && watch.closed && bench.engine.domains["PAIR-CLONE/com.demo"] == nil)
    }

    @Test func unpairedDeviceReconnectsWhenPaired() {
        let phone = bench.connect(bench.hello(.phone, udid: "PHONE-C"))
        #expect(phone.last(.welcome)?.header.paired == false)
        bench.table.pairs.append(DevicePair(id: "PAIR-C", phone: "PHONE-C", watch: "WATCH-C"))
        bench.engine.pairsChanged()
        #expect(phone.closed)
        #expect(bench.connect(bench.hello(.phone, udid: "PHONE-C")).last(.welcome)?.header.paired == true)
    }

    @Test func removedPairClosesConnections() {
        let phone = bench.connect(bench.hello(.phone))
        bench.table.pairs.removeAll { $0 == pairA }
        bench.engine.pairsChanged()
        #expect(phone.closed)
        #expect(bench.connect(bench.hello(.phone)).last(.welcome)?.header.paired == false)
    }
}
