import Foundation
import os

let log = AppLog()

/// Each line goes to the unified log (subsystem th.in.lordgift.LogiSwipe), which keeps info lines
/// only briefly, and to a day's file in ~/Library/Logs/LogiSwipe (`LogFile`), so mis-presses can be
/// looked into days later. Lines say only what the fingers did and what that fired.
struct AppLog: Sendable {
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
/// Its state is used on `queue` only, hence `@unchecked Sendable`.
final class LogFile: @unchecked Sendable {
    static let shared = LogFile()
    static let keepDays = 14
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/LogiSwipe", isDirectory: true)
    /// After the day's file fails to open, it is tried again this many seconds later.
    static let retryDelay: TimeInterval = 60

    private let queue = DispatchQueue(label: "th.in.lordgift.LogiSwipe.logfile", qos: .utility)
    // Used on `queue` only. Gregorian, whatever the user's calendar, so the names sort by date, and
    // the calendar follows the time zone too, so `deleteOld` counts days the way the names do.
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    private var day = ""
    private var file: FileHandle?
    private var retryAt = Date.distantPast

    private init() {}

    func append(_ line: String) {
        let date = Date()
        queue.async { self.write(line, at: date) }
    }

    private func write(_ line: String, at date: Date) {
        let stamp = formatter.string(from: date)
        let today = String(stamp.prefix(10))
        if today != day {
            day = today
            reopen(at: date)
            deleteOld(before: date)
        } else if file == nil, date >= retryAt {
            reopen(at: date)
        }
        guard let handle = file else { return }
        let data = Data("\(stamp) \(line)\n".utf8)
        do {
            try handle.write(contentsOf: data)
        } catch {
            // Open the file again and try once more; if that fails too, wait `retryDelay`.
            reopen(at: date)
            do { try file?.write(contentsOf: data) } catch {
                try? file?.close()
                file = nil
                retryAt = date.addingTimeInterval(Self.retryDelay)
            }
        }
    }

    /// Opens the day's file for appending, creating it readable by the user only. O_APPEND makes
    /// every write go to the end, even with another LogiSwipe writing to it during an update.
    private func reopen(at date: Date) {
        try? file?.close()
        file = nil
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let path = Self.directory.appendingPathComponent("LogiSwipe-\(day).log").path
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        if fd >= 0 {
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            retryAt = date.addingTimeInterval(Self.retryDelay)
        }
    }

    /// Deletes the day files older than the last `keepDays` days, today included. Only names that are
    /// exactly LogiSwipe-yyyy-MM-dd.log, so other files kept there (say LogiSwipe-1.log) stay.
    private func deleteOld(before date: Date) {
        guard let oldest = formatter.calendar.date(byAdding: .day, value: 1 - Self.keepDays, to: date),
              let names = try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path) else { return }
        let keep = "LogiSwipe-\(formatter.string(from: oldest).prefix(10)).log"
        for name in names where Self.isDayFile(name) && name < keep {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(name))
        }
    }

    /// Whether the name is LogiSwipe-yyyy-MM-dd.log.
    static func isDayFile(_ name: String) -> Bool {
        let prefix = "LogiSwipe-", suffix = ".log"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let date = Array(name.utf8.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count))
        guard date.count == 10 else { return false }
        return date.indices.allSatisfy { i in
            i == 4 || i == 7 ? date[i] == UInt8(ascii: "-") : (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(date[i])
        }
    }
}
