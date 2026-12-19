import Foundation
import Combine

/// Sitting time from a separate walk-reminder background agent (not part of this repo); without it nothing shows.
/// The agent does the counting and the nudging; the island only reads its state file.
final class Sitting: ObservableObject {
    /// Active minutes at the laptop. nil when the agent isn't running, so the island shows nothing.
    @Published var minutes: Int?
    /// The agent's own nudge threshold, read from the file so retuning the script needs no rebuild.
    @Published var limit = 45

    init() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    var overdue: Bool { (minutes ?? 0) >= limit }
    var fraction: Double { limit > 0 ? min(1, Double(minutes ?? 0) / Double(limit)) : 0 }

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WalkReminder/state")
    }

    static var logURL: URL { url.deletingLastPathComponent().appendingPathComponent("breaks.log") }

    /// You stood up and moved without leaving the laptop, so the agent can't see it: count it as a break.
    /// The agent picks the zero up on its next tick and carries on from there.
    func reset(state: URL = url, log: URL = logURL) {
        guard let m = minutes else { return }
        try? FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("0 0 \(limit)\n".utf8).write(to: state, options: .atomic)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let line = "\(f.string(from: Date())) stood after \(m)m sitting\n"
        if let h = try? FileHandle(forWritingTo: log) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: log)   // first break logged
        }
        minutes = 0
    }

    /// State older than 3 minutes means the agent is unloaded or the Mac slept: show nothing
    /// rather than a frozen count that looks live.
    func refresh(from url: URL = url) {
        guard let changed = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              Date().timeIntervalSince(changed) < 180,
              let text = try? String(contentsOf: url, encoding: .utf8) else { minutes = nil; return }
        let fields = text.split(whereSeparator: { $0.isWhitespace })
        minutes = fields.first.flatMap { Int($0) }
        if fields.count > 2, let l = Int(fields[2]), l > 0 { limit = l }
    }
}
