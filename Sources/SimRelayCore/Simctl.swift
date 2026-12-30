import Foundation

public enum Simctl {
    public struct Result: Sendable {
        public var status: Int32
        public var output: Data?
        public var error: String
    }

    static let testDevices = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/XCTestDevices")

    static func isTestClone(_ udid: String) -> Bool {
        FileManager.default.fileExists(atPath: testDevices.appendingPathComponent(udid).path)
    }

    public static func run(on udid: String, _ arguments: [String], timeout: Double = 30) -> Result {
        run((isTestClone(udid) ? ["--set", "testing"] : []) + arguments, timeout: timeout)
    }

    public static func run(_ arguments: [String], timeout: Double = 30) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl"] + arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Result(status: -1, output: nil, error: "\(error)") }
        let killer = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var errorData = Data()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errorData = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        group.wait()
        killer.cancel()
        let ok = process.terminationStatus == 0
        return Result(status: process.terminationStatus, output: ok ? data : nil, error: String(decoding: errorData, as: UTF8.self))
    }

    public static func runningApps(_ udid: String) -> Set<String>? {
        guard let data = run(on: udid, ["spawn", udid, "launchctl", "list"], timeout: 10).output else { return nil }
        return parseRunningApps(String(decoding: data, as: UTF8.self))
    }

    public static func parseRunningApps(_ text: String) -> Set<String> {
        var apps = Set<String>()
        for line in text.split(separator: "\n") {
            let columns = line.split(separator: "\t")
            guard columns.count == 3, Int(columns[0]) != nil, columns[2].hasPrefix("UIKitApplication:") else { continue }
            apps.insert(String(columns[2].dropFirst("UIKitApplication:".count).prefix { $0 != "[" }))
        }
        return apps
    }
}
