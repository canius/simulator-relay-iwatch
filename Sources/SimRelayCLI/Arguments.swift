import Foundation

struct UsageError: Error { let message: String }

struct Arguments {
    private(set) var positional: [String] = []
    private var options: [String: String] = [:]
    private var flags: Set<String> = []

    init(_ raw: [String], valued: Set<String>, flags allowed: Set<String>) throws {
        var index = 0
        while index < raw.count {
            let argument = raw[index]
            if argument.hasPrefix("--") {
                let parts = argument.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init)
                let name = parts.first ?? ""
                if allowed.contains(name), parts.count == 1 {
                    flags.insert(name)
                } else if valued.contains(name) {
                    if parts.count == 2 {
                        options[name] = parts[1]
                    } else {
                        index += 1
                        guard index < raw.count else { throw UsageError(message: "--\(name) needs a value") }
                        options[name] = raw[index]
                    }
                } else {
                    throw UsageError(message: "unknown option \(argument)")
                }
            } else {
                positional.append(argument)
            }
            index += 1
        }
    }

    subscript(_ name: String) -> String? { options[name] }
    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func number(_ name: String) throws -> Double? {
        guard let raw = options[name] else { return nil }
        guard let value = Double(raw), value >= 0, value.isFinite else { throw UsageError(message: "--\(name) expects a number") }
        return value
    }
}
