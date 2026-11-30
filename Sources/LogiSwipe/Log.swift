import Foundation
import os

let log = AppLog()

/// Each line goes to the unified log (subsystem th.in.lordgift.LogiSwipe), which keeps info lines
/// only briefly, and to a day's file in ~/Library/Logs/LogiSwipe (`LogFile`), so mis-presses can be
/// looked into days later. Lines say only what the fingers did and what that fired.
struct AppLog {
    private let logger = Logger(subsystem: "th.in.lordgift.LogiSwipe", category: "main")

    func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        LogFile.shared.append(message)
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        LogFile.shared.append("error: " + message)
    }
}

/// Seconds as whole milliseconds, for log lines.
func ms(_ seconds: Double) -> String {
    String(format: "%.0f ms", seconds * 1000)
}

/// Appends log lines to ~/Library/Logs/LogiSwipe/LogiSwipe-<yyyy-MM-dd>.log, a file a day, and deletes
/// the files more than `keepDays` days old. The time is taken when the line is logged; formatting and
/// writing happen on a background queue, so the event tap and HID callbacks never wait on the disk.
final class LogFile {
    static let shared = LogFile()
    static let keepDays = 14
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/LogiSwipe", isDirectory: true)

    private let queue = DispatchQueue(label: "th.in.lordgift.LogiSwipe.logfile", qos: .utility)
    // Used on `queue` only. Gregorian, whatever the user's calendar, so the names sort by date.
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    private var day = ""
    private var file: FileHandle?

    func append(_ line: String) {
        let date = Date()
        queue.async { self.write(line, at: date) }
    }

    private func write(_ line: String, at date: Date) {
        let stamp = formatter.string(from: date)
        let today = String(stamp.prefix(10))
        if today != day { open(today, at: date) }
        try? file?.write(contentsOf: Data("\(stamp) \(line)\n".utf8))
    }

    private func open(_ today: String, at date: Date) {
        try? file?.close()
        file = nil
        day = today
        let manager = FileManager.default
        try? manager.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let url = Self.directory.appendingPathComponent("LogiSwipe-\(today).log")
        if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
        file = try? FileHandle(forWritingTo: url)
        _ = try? file?.seekToEnd()
        deleteOld(before: date)
    }

    /// Deletes the day files older than the last `keepDays` days, today included.
    private func deleteOld(before date: Date) {
        guard let oldest = formatter.calendar.date(byAdding: .day, value: 1 - Self.keepDays, to: date),
              let names = try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path) else { return }
        let keep = "LogiSwipe-\(formatter.string(from: oldest).prefix(10)).log"
        for name in names where name.hasPrefix("LogiSwipe-") && name.hasSuffix(".log") && name < keep {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(name))
        }
    }
}
