import Foundation

/// Appends to ~/Library/Logs/Instant View.log, and starts again past 1 MB.
@MainActor
enum Log {
    private static let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Instant View.log")

    static func write(_ message: String) {
        let line = Data("\(Date().formatted(.iso8601)) \(message)\n".utf8)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if size < 1_000_000, let file = try? FileHandle(forWritingTo: url) {
            defer { try? file.close() }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}
