#if DEBUG && targetEnvironment(simulator) && (os(iOS) || os(watchOS))
import Foundation

final class RelayStorage {
    let installId: String
    let inbox: URL
    private let processedURL: URL
    private var processed: [String]

    init() {
        let files = FileManager.default
        let directory = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("dev.simrelay")
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        let idURL = directory.appendingPathComponent("install-id")
        if let saved = try? String(contentsOf: idURL, encoding: .utf8), !saved.isEmpty {
            installId = saved
        } else {
            installId = UUID().uuidString
            try? installId.write(to: idURL, atomically: true, encoding: .utf8)
        }
        processedURL = directory.appendingPathComponent("processed.json")
        processed = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: processedURL))) ?? []
        inbox = files.temporaryDirectory.appendingPathComponent("dev.simrelay.inbox")
        try? files.removeItem(at: inbox)
    }

    func isProcessed(_ id: String) -> Bool { processed.contains(id) }

    func markProcessed(_ id: String) {
        processed.append(id)
        if processed.count > 1000 { processed.removeFirst(processed.count - 1000) }
        try? JSONEncoder().encode(processed).write(to: processedURL, options: .atomic)
    }
}

func isDebuggerAttached() -> Bool {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    return sysctl(&name, 4, &info, &size, nil, 0) == 0 && info.kp_proc.p_flag & P_TRACED != 0
}
#endif
