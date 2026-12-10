import Foundation
import os

/// Timestamped trace for measuring timing. Off unless a path is set:
///   defaults write local.dockside.Dockside TracePath /path/to/trace.log
/// Lines start with milliseconds since 1970 so they can be merged with other logs.
enum Trace {
    private static let logger = Logger(subsystem: "local.dockside.Dockside", category: "engine")
    private static let path = UserDefaults.standard.string(forKey: "TracePath")
    // Append mode, so lines interleave safely with other processes writing the same file.
    private static let file: UnsafeMutablePointer<FILE>? = path.flatMap { fopen($0, "a") }

    static var enabled: Bool { file != nil }

    static func log(_ message: @autoclosure () -> String) {
        guard let file else { return }
        let text = message()
        logger.debug("\(text, privacy: .public)")
        let ms = Date().timeIntervalSince1970 * 1000
        fputs(String(format: "%.1f  [app] %@\n", ms, text), file)
        fflush(file)
    }
}
