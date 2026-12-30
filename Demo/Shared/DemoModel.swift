import Foundation
import Observation
import SwiftUI
import WatchConnectivity
import WatchSessionKit

@Observable
final class DemoModel: WatchSessionDelegate {
    static let shared = DemoModel()
    private static let commandPrefix = (Bundle.main.object(forInfoDictionaryKey: "WKCompanionAppBundleIdentifier") as? String ?? Bundle.main.bundleIdentifier ?? "") + "."

    enum Command: String, CaseIterable, Identifiable {
        case message, request, data, dataRequest, silent, burst, context, userInfo, file, oversize, unsupported, limits, fallbackStatus
        var id: String { rawValue }
        var title: String {
            switch self {
            case .message: return "发消息"
            case .request: return "请求并等回复"
            case .data: return "发 Data"
            case .dataRequest: return "Data 请求"
            case .silent: return "对方不回复"
            case .burst: return "连续 5 次请求"
            case .context: return "更新 context"
            case .userInfo: return "排队 3 条 userInfo"
            case .file: return "传 3 MB 文件"
            case .oversize: return "超限消息"
            case .unsupported: return "非法类型"
            case .limits: return "大小上限"
            case .fallbackStatus: return "记录状态"
            }
        }
    }

    private(set) var reachable = false
    private(set) var activated = false
    private(set) var counter = 0
    private(set) var lines: [String] = []
    @ObservationIgnored private var session: WatchSessionProtocol { WatchSession.default }
    @ObservationIgnored private let logQueue = DispatchQueue(label: "demo.log")
    @ObservationIgnored private let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("demo.log")

    func start() {
        log("launch")
        observeCommands()
        session.delegate = self
        session.activate()
    }

    func run(_ command: Command) {
        log("run \(command.rawValue)")
        let stamp = Int(Int64(Date().timeIntervalSince1970 * 1000) % 1_000_000)
        switch command {
        case .message:
            session.sendMessage(["path": "/counter", "value": stamp], replyHandler: nil) { self.log("error message \(self.code($0))") }
        case .request:
            request(stamp)
        case .silent:
            session.sendMessage(["path": "/silent"], replyHandler: { _ in self.log("reply silent") }) { self.log("error silent \(self.code($0))") }
        case .burst:
            burst(5)
        case .data:
            session.sendMessageData(Data("raw-\(stamp)".utf8), replyHandler: nil) { self.log("error data \(self.code($0))") }
        case .dataRequest:
            session.sendMessageData(Data("raw-\(stamp)".utf8), replyHandler: { self.log("reply data \($0.count)") }) { self.log("error dataRequest \(self.code($0))") }
        case .context:
            do {
                try session.updateApplicationContext(["path": "/context", "value": stamp, "date": Date(), "blob": Data([1, 2, 3])])
                log("sent context \(stamp)")
            } catch { log("error context \(code(error))") }
        case .userInfo:
            for index in 1 ... 3 { session.transferUserInfo(["path": "/queue", "index": index]) }
            log("outstanding \(session.outstandingUserInfoTransfers.count)")
        case .file:
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("payload.bin")
            try? Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: url)
            session.transferFile(url, metadata: ["path": "/file", "sum": checksum(url)])
        case .oversize:
            session.sendMessage(["blob": noise(70_000)], replyHandler: nil) { self.log("error oversize \(self.code($0))") }
        case .unsupported:
            session.sendMessage(["bad": NSNull()], replyHandler: nil) { self.log("error unsupported \(self.code($0))") }
        case .limits:
            limits()
        case .fallbackStatus:
            var state = "status session=\(type(of: session)) activation=\(session.activationState.rawValue) reachable=\(session.isReachable) received=\(session.receivedApplicationContext["value"] ?? "none")"
            #if os(iOS)
            state += " paired=\(session.isPaired) installed=\(session.isWatchAppInstalled)"
            #endif
            log(state)
        }
    }

    private func request(_ stamp: Int) {
        session.sendMessage(["path": "/echo", "value": stamp], replyHandler: { self.log("reply echo \($0["value"] ?? "?") ok=\($0["value"] as? Int == stamp)") }) {
            self.log("error request \(self.code($0))")
        }
    }

    private func noise(_ count: Int) -> Data { Data((0 ..< count).map { _ in UInt8.random(in: 0 ... 255) }) }

    private func limits() {
        for size in [65_000, 66_000] {
            session.sendMessage(["blob": noise(size)], replyHandler: nil) { self.log("limit message noise \(size) \(self.code($0))") }
            session.sendMessageData(noise(size), replyHandler: nil) { self.log("limit data noise \(size) \(self.code($0))") }
        }
        for size in [65_536, 65_537] {
            session.sendMessageData(Data(count: size), replyHandler: nil) { self.log("limit data zeros \(size) \(self.code($0))") }
        }
        session.sendMessage(["blob": Data(count: 1_000_000)], replyHandler: nil) { self.log("limit message zeros 1000000 \(self.code($0))") }
        for (name, value) in [("noise 261000", noise(261_000)), ("noise 263000", noise(263_000)), ("zeros 1000000", Data(count: 1_000_000))] {
            do { try session.updateApplicationContext(["blob": value]) } catch { log("limit context \(name) \(code(error))") }
        }
        log("limits done")
    }

    private func burst(_ remaining: Int) {
        guard remaining > 0 else { return log("burst done") }
        session.sendMessage(["path": "/echo", "value": remaining], replyHandler: { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.burst(remaining - 1) }
        }) { self.log("error burst \(remaining) \(self.code($0))") }
    }

    private func checksum(_ url: URL) -> Int {
        ((try? Data(contentsOf: url)) ?? Data()).reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7FFF_FFFF }
    }

    private func code(_ error: Error) -> Int { (error as NSError).code }

    private func log(_ text: String) {
        let line = String(format: "%.3f %@", Date().timeIntervalSince1970, text)
        logQueue.async { [logURL] in
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(Data((line + "\n").utf8))
                try? handle.close()
            } else {
                try? Data((line + "\n").utf8).write(to: logURL)
            }
        }
        DispatchQueue.main.async {
            self.lines.insert(text, at: 0)
            if self.lines.count > 30 { self.lines.removeLast() }
        }
    }

    private func observeCommands() {
        for command in Command.allCases {
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, name, _, _ in
                guard let raw = name?.rawValue as String?, let command = Command(rawValue: String(raw.dropFirst(DemoModel.commandPrefix.count))) else { return }
                DispatchQueue.main.async { DemoModel.shared.run(command) }
            }, (DemoModel.commandPrefix + command.rawValue) as CFString, nil, .deliverImmediately)
        }
    }

    // MARK: - WatchSessionDelegate

    func session(_ session: WatchSessionProtocol, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        log("activated \(activationState.rawValue) \(type(of: session)) reachable=\(session.isReachable) received=\(session.receivedApplicationContext["value"] ?? "none") \(error.map { $0.localizedDescription } ?? "")")
        let reachable = session.isReachable
        DispatchQueue.main.async { self.activated = activationState == .activated; self.reachable = reachable }
    }

    func sessionReachabilityDidChange(_ session: WatchSessionProtocol) {
        let reachable = session.isReachable
        log("reachable \(reachable)")
        DispatchQueue.main.async { self.reachable = reachable }
    }

    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any]) {
        log("message \(message["path"] ?? "-") \(message["value"] ?? "-") main=\(Thread.isMainThread)")
        if let value = message["value"] as? Int { DispatchQueue.main.async { self.counter = value } }
    }

    func session(_ session: WatchSessionProtocol, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        log("request \(message["path"] ?? "-") \(message["value"] ?? "-")")
        if message["path"] as? String == "/echo" { replyHandler(message) }
    }

    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data) { log("data \(String(decoding: messageData, as: UTF8.self))") }

    func session(_ session: WatchSessionProtocol, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        log("dataRequest \(messageData.count)")
        replyHandler(messageData)
    }

    func session(_ session: WatchSessionProtocol, didReceiveApplicationContext applicationContext: [String: Any]) {
        log("context \(applicationContext["value"] ?? "-") date=\(applicationContext["date"] is Date) blob=\((applicationContext["blob"] as? Data)?.count ?? 0)")
        if let value = applicationContext["value"] as? Int { DispatchQueue.main.async { self.counter = value } }
    }

    func session(_ session: WatchSessionProtocol, didReceiveUserInfo userInfo: [String: Any]) { log("userInfo \(userInfo["index"] ?? "-")") }

    func session(_ session: WatchSessionProtocol, didFinish userInfoTransfer: WatchUserInfoTransfer, error: Error?) {
        log("finished userInfo \(userInfoTransfer.userInfo["index"] ?? "-") error=\(error.map(code) ?? 0)")
    }

    func session(_ session: WatchSessionProtocol, didReceive file: WatchFile) {
        log("file \(file.fileURL.lastPathComponent) ok=\(checksum(file.fileURL) == file.metadata?["sum"] as? Int)")
    }

    func session(_ session: WatchSessionProtocol, didFinish fileTransfer: WatchFileTransfer, error: Error?) {
        log("finished file error=\(error.map(code) ?? 0) progress=\(fileTransfer.progress.fractionCompleted)")
    }

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WatchSessionProtocol) {}
    func sessionDidDeactivate(_ session: WatchSessionProtocol) { session.activate() }
    func sessionWatchStateDidChange(_ session: WatchSessionProtocol) { log("watchState paired=\(session.isPaired)") }
    #endif
}

struct DemoView: View {
    let model = DemoModel.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("会话", value: model.activated ? "已激活" : "未激活")
                    LabeledContent("对端", value: model.reachable ? "可达" : "不可达")
                    LabeledContent("最近数值", value: String(model.counter))
                }
                Section("操作") {
                    ForEach(DemoModel.Command.allCases) { command in
                        Button(command.title) { model.run(command) }.accessibilityIdentifier(command.rawValue)
                    }
                }
                Section("记录") {
                    ForEach(Array(model.lines.enumerated()), id: \.offset) { Text($0.element).font(.caption2) }
                }
            }
            .navigationTitle("Relay Demo")
        }
    }
}
