import Foundation
import SimRelayWire

enum LaunchAgent {
    static let label = "dev.simrelay.agent"
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let support = home.appendingPathComponent("Library/Application Support/sim-relay")
    static let plist = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    static let binary = support.appendingPathComponent("bin/sim-relay")
    private static var domain: String { "gui/\(getuid())" }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static func install(port: UInt16) throws -> String {
        guard let developer = developerDirectory() else {
            throw Failure(description: "no Xcode with simctl found; set DEVELOPER_DIR and run again")
        }
        let files = FileManager.default
        try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        let source = Bundle.main.executableURL!.resolvingSymlinksInPath()
        if source.path != binary.resolvingSymlinksInPath().path {
            let staged = binary.appendingPathExtension("new")
            try? files.removeItem(at: staged)
            try files.copyItem(at: source, to: staged)
            guard rename(staged.path, binary.path) == 0 else { throw Failure(description: "cannot replace \(binary.path)") }
        }
        let data = try PropertyListSerialization.data(fromPropertyList: definition(port: port, developer: developer), format: .xml, options: 0)
        try data.write(to: plist, options: .atomic)
        launchctl(["bootout", "\(domain)/\(label)"])
        var status: Int32 = -1
        for _ in 0 ..< 20 {
            status = launchctl(["bootstrap", domain, plist.path])
            if status == 0 { break }
            usleep(250_000)
        }
        guard status == 0 else { throw Failure(description: "launchctl bootstrap failed with status \(status)") }
        return developer
    }

    static func uninstall() throws {
        launchctl(["bootout", "\(domain)/\(label)"])
        for url in [plist, support] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    static func definition(port: UInt16, developer: String) -> [String: Any] {
        func socket(_ host: String, _ family: String) -> [String: Any] {
            ["SockNodeName": host, "SockServiceName": String(port), "SockFamily": family, "SockType": "stream"]
        }
        return [
            "Label": label,
            "ProgramArguments": [binary.path, "serve", "--launchd", "--port", String(port)],
            "EnvironmentVariables": ["DEVELOPER_DIR": developer],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ProcessType": "Interactive",
            "Sockets": ["Listeners": [socket("127.0.0.1", "IPv4"), socket("::1", "IPv6")]],
        ]
    }

    static func developerDirectory() -> String? {
        var candidates = [ProcessInfo.processInfo.environment["DEVELOPER_DIR"]]
        candidates.append(try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? []
        candidates += apps.filter { $0.hasPrefix("Xcode") && $0.hasSuffix(".app") }.sorted().map { "/Applications/\($0)/Contents/Developer" }
        return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: "\($0)/usr/bin/simctl") }
    }

    static func inheritedSockets() throws -> [Int32] {
        var pointer: UnsafeMutablePointer<Int32>?
        var count = 0
        let status = activateSocket("Listeners", &pointer, &count)
        guard status == 0, let pointer else { throw Failure(description: "launchd socket activation failed: \(String(cString: strerror(status)))") }
        defer { free(pointer) }
        return Array(UnsafeBufferPointer(start: pointer, count: count))
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

@_silgen_name("launch_activate_socket")
private func activateSocket(_ name: UnsafePointer<CChar>, _ fds: UnsafeMutablePointer<UnsafeMutablePointer<Int32>?>,
                            _ count: UnsafeMutablePointer<Int>) -> Int32
