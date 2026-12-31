import Foundation
import SayTypeCore

enum AppLog {
    static let url = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Logs/SayType.log")

    private static let writer = AsyncFileLogWriter(url: url)

    static func write(_ message: String) {
        writer.write(message)
    }

    static func flush() {
        writer.flush()
    }
}
