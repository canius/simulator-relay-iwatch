import Foundation
import SimRelayCore
import SimRelayWeb
import SimRelayWire

let version = "0.1.0"
let help = """
sim-relay \(version): relay between paired iPhone and Apple Watch simulators

  serve                         run the relay in the foreground
  install | uninstall           manage the LaunchAgent
  status                        show pairs, sessions and connection state
  check [--require phone,watch] [--timeout s]
  mark                          remember the current event position
  wait [--path p] [--type t] [--direction phone-to-watch|watch-to-phone]
       [--stage delivered|replied] [--timeout s] [--after-seq n] [--allow-retry]
  log [--since 30s|5m|epoch] [--after-seq n]
  wake [--target phone|watch]   open an app in the foreground
  auto-wake on|off              background wake of the phone app
  simulate online|offline|delay <ms>
  reset                         clear queues, contexts and simulation
  delete                        remove the session of apps that are no longer running
  web                           open the control page

Options: --device <udid> --bundle-id <id> --port <port> --json
Exit codes: 0 ok, 1 timeout or delivery failure, 2 environment problem, 64 usage error
"""

struct Failure: Codable {
    var ok = false
    var reason: String
    var detail: String
}

var json = false

func emit<T: Encodable>(_ value: T, _ text: @autoclosure () -> String) {
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try! encoder.encode(value), as: UTF8.self))
    } else {
        print(text())
    }
}

func fail(_ code: Int32, _ reason: String, _ detail: String) -> Never {
    if json {
        emit(Failure(reason: reason, detail: detail), "")
    } else {
        FileHandle.standardError.write(Data("error: \(detail)\n".utf8))
    }
    exit(code)
}

func describe(_ event: RelayEvent) -> String {
    let result = event.errorCode.map { "\(event.status.rawValue)(\($0))" } ?? event.status.rawValue
    let duration = event.durationMs.map { " \($0)ms" } ?? ""
    return "#\(event.seq) \(event.direction.rawValue) \(event.type.rawValue) \(event.path ?? "-") \(event.bytes)B \(result)\(duration)"
}

func describe(_ side: SideStatus, _ role: String) -> String {
    let state = side.connected ? (side.active ? "online" : "suspended") : "not connected"
    let wakes = side.wakeRequests.map { ", wake requests \($0)" } ?? ""
    return "    \(role): \(state)  \(side.bundleId)  \(side.name ?? side.udid ?? "-")  queued \(side.queuedTransfers)\(wakes)"
}

func describe(_ domain: DomainStatus) -> String {
    "  \(domain.companionBundleId)  pair \(domain.pairId)  \(domain.simulation)  auto-wake \(domain.autoWake ? "on" : "off")\n"
        + describe(domain.phone, "phone") + "\n" + describe(domain.watch, "watch")
}

func sinceTime(_ raw: String) throws -> String {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
    if let last = raw.last, let unit = units[last], let value = Double(raw.dropLast()) {
        return String(Date().timeIntervalSince1970 - value * unit)
    }
    guard let epoch = Double(raw) else { throw UsageError(message: "--since expects 30s, 5m, 1h or an epoch time") }
    return String(epoch)
}

func run() throws {
    var raw = Array(CommandLine.arguments.dropFirst())
    json = raw.contains("--json")
    guard let command = raw.first, !["help", "--help", "-h"].contains(command) else { return print(help) }
    if command == "--version" { return print(version) }
    raw.removeFirst()

    let perCommand: [String: (valued: Set<String>, flags: Set<String>)] = [
        "serve": (["state-dir"], ["launchd"]), "install": ([], []), "uninstall": ([], []), "status": ([], []), "web": ([], []),
        "check": (["require", "timeout"], []), "mark": ([], []), "reset": ([], []), "delete": ([], []), "auto-wake": ([], []), "simulate": ([], []),
        "wait": (["path", "type", "direction", "stage", "timeout", "after-seq"], ["allow-retry"]),
        "log": (["since", "after-seq"], []), "wake": (["target"], []),
    ]
    guard let spec = perCommand[command] else { throw UsageError(message: "unknown command \(command)") }
    let arguments = try Arguments(raw, valued: spec.valued.union(["device", "bundle-id", "port"]), flags: spec.flags.union(["json"]))
    let expected = ["auto-wake": 1 ... 1, "simulate": 1 ... 2][command] ?? 0 ... 0
    guard expected.contains(arguments.positional.count) else { throw UsageError(message: "unexpected arguments for \(command)") }

    let portText = arguments["port"] ?? ProcessInfo.processInfo.environment[RelayWire.portEnvironmentKey]
    guard let port = portText.map({ UInt16($0) }) ?? RelayWire.defaultPort, port > 0 else { throw UsageError(message: "invalid port") }
    let client = Client(port: port)
    let target: [String: String?] = ["device": arguments["device"], "bundleId": arguments["bundle-id"]]

    func control(_ path: String, _ query: [String: String?] = [:]) throws -> ControlReport {
        try client.call("POST", path, target.merging(query) { $1 })
    }

    switch command {
    case "serve":
        try serve(arguments, port: port)
    case "install":
        let developer = try LaunchAgent.install(port: port)
        var report: StatusReport?
        for _ in 0 ..< 40 where report == nil {
            report = try? client.call("GET", "/api/status")
            if report == nil { usleep(250_000) }
        }
        guard let report else { fail(2, "environment", "installed, but the relay does not answer on port \(port)") }
        emit(report, "installed sim-relay \(report.build) on port \(port) using \(developer)")
    case "uninstall":
        try LaunchAgent.uninstall()
        emit(ControlReport(ok: true), "uninstalled")
    case "status":
        let report: StatusReport = try client.call("GET", "/api/status")
        emit(report, """
        relay \(report.build), protocol \(report.protocolVersion), events \(report.lastSeq), pairs from \(report.pairSource.rawValue)
        pairs:
        \(report.pairs.map { "  \($0.phoneName ?? $0.phone) <-> \($0.watchName ?? $0.watch)  \($0.id)" }.joined(separator: "\n"))
        sessions:
        \(report.domains.isEmpty ? "  none" : report.domains.map(describe).joined(separator: "\n"))
        """ + report.rejected.map { "\nrejected \($0.bundleId): \($0.reason)" }.joined())
        if report.protocolVersion != RelayWire.protocolVersion || !report.rejected.isEmpty { exit(2) }
    case "check":
        let status: StatusReport = try client.call("GET", "/api/status")
        guard status.protocolVersion == RelayWire.protocolVersion else {
            fail(2, "environment", "relay protocol \(status.protocolVersion) does not match command line \(RelayWire.protocolVersion); run sim-relay install")
        }
        let deadline = Date().addingTimeInterval(try arguments.number("timeout") ?? (arguments["require"] == nil ? 0 : 10))
        var report: CheckReport
        while true {
            report = try client.call("GET", "/api/check", target.merging(["require": arguments["require"]]) { $1 })
            if report.ok || Date() >= deadline { break }
            usleep(300_000)
        }
        emit(report, report.ok ? "ok" : report.problems.map { "problem: \($0)" }.joined(separator: "\n"))
        if !report.ok { exit(2) }
    case "mark":
        let report = try control("/api/mark")
        emit(report, "\(report.mark ?? 0)")
    case "reset":
        let report = try control("/api/reset")
        emit(report, report.domain.map { "reset \($0)" } ?? "nothing to reset")
    case "delete":
        let report = try control("/api/delete")
        emit(report, "deleted \(report.domain ?? "")")
    case "auto-wake":
        emit(try control("/api/auto-wake", ["value": arguments.positional[0]]), "auto-wake \(arguments.positional[0])")
    case "simulate":
        let ms = arguments.positional.count > 1 ? arguments.positional[1] : nil
        emit(try control("/api/simulate", ["mode": arguments.positional[0], "ms": ms]), "simulating \(arguments.positional.joined(separator: " "))")
    case "wake":
        let role = arguments["target"] ?? "phone"
        emit(try control("/api/launch", ["target": role]), "opened \(role) app")
    case "log":
        let report: LogReport = try client.call("GET", "/api/log", target.merging([
            "since": try arguments["since"].map(sinceTime), "afterSeq": arguments["after-seq"],
        ]) { $1 })
        emit(report, report.events.map(describe).joined(separator: "\n"))
    case "wait":
        let timeout = try arguments.number("timeout") ?? 10
        let after = try arguments.number("after-seq").map { String(Int($0)) }
        let report: WaitReport
        do {
            report = try client.call("GET", "/api/wait", target.merging([
                "path": arguments["path"], "type": arguments["type"], "direction": arguments["direction"],
                "stage": arguments["stage"], "afterSeq": after, "allowRetry": arguments.has("allow-retry") ? "1" : nil,
            ]) { $1 }, timeout: max(timeout, 0.05))
        } catch ClientError.timeout {
            emit(WaitReport(ok: false, reason: "timeout", detail: "no matching message within \(timeout)s"), "timeout")
            exit(1)
        }
        emit(report, report.event.map(describe) ?? report.detail ?? "")
        if !report.ok { exit(report.reason == "environment" ? 2 : 1) }
    case "web":
        let _: StatusReport = try client.call("GET", "/api/status")
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["http://localhost:\(port)/"]
        try open.run()
        emit(ControlReport(ok: true), "opened http://localhost:\(port)/")
    default:
        break
    }
}

func serve(_ arguments: Arguments, port: UInt16) throws {
    let directory = arguments["state-dir"].map { URL(fileURLWithPath: $0) } ?? LaunchAgent.support.appendingPathComponent("state")
    if ProcessInfo.processInfo.environment["DEVELOPER_DIR"] == nil, let developer = LaunchAgent.developerDirectory() {
        setenv("DEVELOPER_DIR", developer, 1)
    }
    let sockets = arguments.has("launchd") ? try LaunchAgent.inheritedSockets() : try ListeningSockets.bind(port: port)
    var options = ServerOptions(port: port, stateDirectory: directory, build: version)
    options.page = ControlPage.html
    options.log = { print($0) }
    setvbuf(stdout, nil, _IOLBF, 0)
    let server = try RelayServer(options: options)
    server.start(sockets: sockets)
    print("sim-relay \(version) listening on localhost:\(port)")
    let signals = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { server.stop(); exit(0) }
        source.resume()
        return source
    }
    withExtendedLifetime((server, signals)) { dispatchMain() }
}

do {
    try run()
} catch let error as UsageError {
    fail(64, "usage", error.message)
} catch ClientError.unavailable(let detail) {
    fail(2, "environment", detail)
} catch ClientError.timeout {
    fail(2, "environment", "relay did not answer in time")
} catch ClientError.api(let error) {
    fail(error.kind == .usage ? 64 : 2, error.kind.rawValue, error.error)
} catch {
    fail(2, "environment", "\(error)")
}
