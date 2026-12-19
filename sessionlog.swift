import Foundation

/// Completed focus sessions per day, saved as JSON in Application Support (survives rebuilds and permission resets).
struct SessionLog: Codable, Equatable {
    var days: [String: Int] = [:]   // "2026-12-03": 4

    static func key(_ d: Date, _ cal: Calendar = .current) -> String {
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    func count(on d: Date, _ cal: Calendar = .current) -> Int { days[Self.key(d, cal)] ?? 0 }

    mutating func add(on d: Date, _ cal: Calendar = .current) { days[Self.key(d, cal), default: 0] += 1 }

    func total(inMonthOf d: Date, _ cal: Calendar = .current) -> Int {
        let month = Self.key(d, cal).prefix(8)   // "2026-12-"
        return days.filter { $0.key.hasPrefix(month) }.values.reduce(0, +)
    }

    /// Days in a row with at least one session, ending today. No session yet today doesn't break it.
    func streak(endingAt today: Date, _ cal: Calendar = .current) -> Int {
        var d = cal.startOfDay(for: today)
        if count(on: d, cal) == 0 { d = cal.date(byAdding: .day, value: -1, to: d)! }
        var n = 0
        while count(on: d, cal) > 0 {
            n += 1
            d = cal.date(byAdding: .day, value: -1, to: d)!
        }
        return n
    }

    /// Colour shade 0–4: none, 1, 2–3, 4–5, 6+.
    static func level(_ n: Int) -> Int { n <= 0 ? 0 : n == 1 ? 1 : n <= 3 ? 2 : n <= 5 ? 3 : 4 }

    // MARK: File

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniPlayer/pomodoro-sessions.json")
    }

    static func load(from url: URL = url) -> SessionLog {
        guard let data = try? Data(contentsOf: url) else { return SessionLog() } // first run
        if let log = try? JSONDecoder().decode(SessionLog.self, from: data) { return log }
        // Unreadable file: set it aside instead of letting the next save overwrite your history.
        try? FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json"))
        return SessionLog()
    }

    func save(to url: URL = url) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
