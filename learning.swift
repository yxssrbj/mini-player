import Foundation

/// Learning progress shown under the focus heatmap. Claude rewrites the file after each learning session,
/// in step with the claude.ai learning tracker; the island only reads it.
struct LearningProgress: Codable, Equatable {
    var project: String
    var done: Int
    var total: Int
    var hours: Double
    var next: String?
    var goal: String? = nil   // what finishing the next milestone lets you do
    var trackerURL: String

    var fraction: Double { total > 0 ? min(1, max(0, Double(done) / Double(total))) : 0 }

    /// Only a web link opens from the island.
    var link: URL? { URL(string: trackerURL).flatMap { $0.scheme == "https" ? $0 : nil } }

    static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniPlayer/learning.json")
    }

    /// nil when the file is missing or unreadable: the island then shows nothing for it.
    static func load(from url: URL = url) -> LearningProgress? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LearningProgress.self, from: data)
    }
}
