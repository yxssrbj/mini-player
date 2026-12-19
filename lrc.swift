import Foundation

/// One timed lyric line.
struct LyricLine: Equatable {
    let time: Double   // seconds into the song
    let text: String
}

/// Parses LRC synced lyrics ("[01:02.50] words"). A line may carry several timestamps; tags like [ar: …] are skipped.
/// Empty timed lines (instrumental breaks) become "♪".
func parseLRC(_ lrc: String) -> [LyricLine] {
    let stamp = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#)
    var out: [LyricLine] = []
    for raw in lrc.components(separatedBy: .newlines) {
        let ns = raw as NSString
        let matches = stamp.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { continue }
        let text = ns.substring(from: last.range.location + last.range.length).trimmingCharacters(in: .whitespaces)
        for m in matches {
            let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let sec = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
            out.append(LyricLine(time: min * 60 + sec, text: text.isEmpty ? "♪" : text))
        }
    }
    return out.sorted { $0.time < $1.time }
}

/// Index of the line being sung at `position`, or nil before the first line.
func currentLine(_ lines: [LyricLine], at position: Double) -> Int? {
    lines.lastIndex { $0.time <= position }
}

/// True when the first letter is from a right-to-left script (Arabic, Hebrew, Persian, Urdu…).
func isRightToLeft(_ s: String) -> Bool {
    guard let c = s.unicodeScalars.first(where: { CharacterSet.letters.contains($0) }) else { return false }
    return (0x0590...0x08FF).contains(c.value) || (0xFB1D...0xFEFF).contains(c.value)
}
