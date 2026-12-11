import Foundation
import os

/// Thread-safe in-memory log shown in the Diagnostics window, mirrored to the unified log
/// (Console.app, subsystem "CWStation").
public final class DiagnosticLog: @unchecked Sendable {
    public static let shared = DiagnosticLog()

    public enum Level: String { case debug, info, warning, error }
    public struct Entry: Identifiable {
        public let id: Int
        public let date: Date
        public let level: Level
        public let category: String
        public let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var nextID = 0
    private let capacity = 2000
    private let logger = Logger(subsystem: "CWStation", category: "app")
    /// Called (on an arbitrary thread) whenever an entry is added.
    public var onChange: (() -> Void)?

    public func log(_ level: Level, _ category: String, _ message: String) {
        lock.lock()
        entries.append(Entry(id: nextID, date: Date(), level: level, category: category, message: message))
        nextID += 1
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        lock.unlock()
        switch level {
        case .debug: logger.debug("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .info: logger.info("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .warning: logger.warning("[\(category, privacy: .public)] \(message, privacy: .public)")
        case .error: logger.error("[\(category, privacy: .public)] \(message, privacy: .public)")
        }
        onChange?()
    }

    public func snapshot() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    public func exportText() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return snapshot().map { "\(f.string(from: $0.date)) \($0.level.rawValue.uppercased()) [\($0.category)] \($0.message)" }
            .joined(separator: "\n")
    }
}

public func diag(_ level: DiagnosticLog.Level = .info, _ category: String, _ message: String) {
    DiagnosticLog.shared.log(level, category, message)
}
