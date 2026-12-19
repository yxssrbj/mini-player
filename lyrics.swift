import SwiftUI

// Synced lyrics for the playing Spotify song, from LRCLIB (lrclib.net: free, no account).
// Only the song title, artist and length are sent.

@MainActor
final class Lyrics: ObservableObject {
    @Published var lines: [LyricLine] = []   // synced, when available
    @Published var plain = ""                // fallback when a song only has unsynced lyrics
    @Published var status = ""
    private var loadedKey = ""

    /// Most lines in a right-to-left script: line the lyrics up on the right.
    var rightToLeft: Bool {
        let texts = lines.isEmpty ? plain.components(separatedBy: .newlines) : lines.map(\.text)
        let words = texts.filter { $0 != "♪" && !$0.isEmpty }
        return words.filter(isRightToLeft).count * 2 > words.count
    }

    private struct Hit: Decodable {
        let syncedLyrics: String?
        let plainLyrics: String?
        let instrumental: Bool?
    }

    func load(title: String, artist: String, duration: Double) async {
        let key = "\(artist)|\(title)"
        guard !title.isEmpty, key != loadedKey else { return }
        loadedKey = key
        lines = []; plain = ""; status = "Looking for lyrics…"

        let q = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        // Exact match first (title + artist + length); then a looser search.
        var hits: [Hit] = []
        if let h: Hit = await fetch("get", q + [URLQueryItem(name: "duration", value: String(Int(duration.rounded())))]) { hits = [h] }
        if !hits.contains(where: { $0.syncedLyrics != nil }), let found: [Hit] = await fetch("search", q) { hits += found }
        guard loadedKey == key else { return } // the song changed while we waited

        if let synced = hits.lazy.compactMap(\.syncedLyrics).first.map(parseLRC), !synced.isEmpty {
            lines = synced; status = ""
        } else if let p = hits.lazy.compactMap(\.plainLyrics).first(where: { !$0.isEmpty }) {
            plain = p; status = ""
        } else if hits.contains(where: { $0.instrumental == true }) {
            status = "Instrumental ♪"
        } else {
            status = "No lyrics found for this song."
        }
    }

    private func fetch<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async -> T? {
        var c = URLComponents(string: "https://lrclib.net/api/\(path)")!
        c.queryItems = query
        var req = URLRequest(url: c.url!, timeoutInterval: 8)
        req.setValue("MiniPlayer notch app", forHTTPHeaderField: "User-Agent") // LRCLIB asks clients to name themselves
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Full-screen lyrics

/// Covers the screen with the song: big artwork and controls on the left, synced lyrics on the right.
@MainActor
enum LyricsScreen {
    private static var window: NSPanel?
    private static var escMonitor: Any?

    static func show(sp: Spotify, lyrics: Lyrics) {
        guard window == nil else { return }
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        let w = IslandPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.level = NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1) // over the menu bar and the island
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.backgroundColor = .black
        w.hidesOnDeactivate = false
        w.contentView = NSHostingView(rootView: LyricsScreenView(sp: sp, lyrics: lyrics, close: hide))
        w.setFrame(screen.frame, display: true)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil) // key, so Esc closes it
        NSAnimationContext.runAnimationGroup { $0.duration = 0.35; w.animator().alphaValue = 1 }
        window = w
        // Esc closes it (SwiftUI's onExitCommand needs a focused control, which this screen doesn't have).
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53, window != nil { hide(); return nil }
            return e
        }
    }

    static func hide() {
        guard let w = window else { return }
        window = nil
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; w.animator().alphaValue = 0 }) { w.orderOut(nil) }
    }
}

struct LyricsScreenView: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var lyrics: Lyrics
    let close: () -> Void

    var body: some View {
        GeometryReader { g in
            ZStack {
                Color.black
                // Whole-screen glow from the artwork.
                cover.scaleEffect(1.3).blur(radius: 90).opacity(0.55)
                    .frame(width: g.size.width, height: g.size.height).clipped()
                HStack(spacing: 0) {
                    // Sharp artwork filling the left half, melting into the lyrics side.
                    cover.frame(width: g.size.width * 0.5, height: g.size.height).clipped()
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                                             startPoint: .leading, endPoint: .trailing))
                        .overlay(alignment: .bottomLeading) { controls.frame(width: 400).padding(60) }
                    words.frame(width: g.size.width * 0.5)
                }
            }
            .overlay(alignment: .top) {
                Button(action: close) { Capsule().fill(.white.opacity(0.5)).frame(width: 36, height: 5).padding(14) }
                    .buttonStyle(Squish()).help("Close (Esc)")
            }
        }
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .task(id: sp.title) { await lyrics.load(title: sp.title, artist: sp.artist, duration: sp.duration) }
    }

    var cover: some View {
        AsyncImage(url: sp.artURL) { $0.resizable().aspectRatio(contentMode: .fill) } placeholder: { Color.black }
    }

    // MARK: Left: song, progress, controls, volume

    var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(sp.title).font(.system(size: 17, weight: .bold)).lineLimit(1)
                Text(sp.artist).font(.system(size: 15)).opacity(0.65).lineLimit(1)
            }
            TimelineView(.animation(minimumInterval: 0.25, paused: !sp.playing)) { tl in
                let pos = sp.livePosition(at: tl.date)
                VStack(spacing: 6) {
                    GeometryReader { bar in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.25))
                            Capsule().fill(.white).frame(width: bar.size.width * pos / sp.duration)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { p in sp.send("set player position to \(Int(p.x / bar.size.width * sp.duration))") }
                    }
                    .frame(height: 5)
                    HStack { Text(clock(pos)); Spacer(); Text("-" + clock(sp.duration - pos)) }
                        .font(.system(size: 11, weight: .medium).monospacedDigit()).opacity(0.6)
                }
            }
            HStack {
                IconButton(symbol: "shuffle", size: 14) { sp.send("set shuffling to not shuffling") }.opacity(sp.shuffling ? 1 : 0.5)
                Spacer()
                IconButton(symbol: "backward.fill", size: 24) { sp.send("previous track") }
                Spacer()
                IconButton(symbol: sp.playing ? "pause.fill" : "play.fill", size: 32) { sp.send("playpause") }
                Spacer()
                IconButton(symbol: "forward.fill", size: 24) { sp.send("next track") }
                Spacer()
                IconButton(symbol: "repeat", size: 14) { sp.send("set repeating to not repeating") }.opacity(sp.repeating ? 1 : 0.5)
            }
            HStack(spacing: 10) {
                VolumeSlider(sp: sp)
                Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).opacity(0.6)
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 10)
    }

    // MARK: Right: lyrics

    @ViewBuilder var words: some View {
        if !lyrics.lines.isEmpty { synced }
        else if !lyrics.plain.isEmpty {
            ScrollView {
                Text(lyrics.plain).font(.system(size: 26, weight: .bold)).opacity(0.8)
                    .multilineTextAlignment(lyrics.rightToLeft ? .trailing : .leading)
                    .frame(maxWidth: .infinity, alignment: lyrics.rightToLeft ? .trailing : .leading).padding(.vertical, 120)
            }
            .scrollIndicators(.never).padding(.horizontal, 40)
        } else {
            Text(lyrics.status).font(.system(size: 20, weight: .semibold)).opacity(0.55)
        }
    }

    var synced: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !sp.playing)) { tl in
            // Nudged slightly ahead so a line lights up as it starts, not just after.
            let now = currentLine(lyrics.lines, at: sp.livePosition(at: tl.date) + 0.3)
            let rtl = lyrics.rightToLeft
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(Array(lyrics.lines.enumerated()), id: \.offset) { i, line in
                            LyricRow(text: line.text, rtl: rtl, state: i == now ? 0 : (now.map { i < $0 } ?? false) ? -1 : 1) {
                                sp.send("set player position to \(line.time)")
                            }
                            .id(i)
                        }
                    }
                    .padding(.vertical, 400) // lets the first and last lines reach the middle
                }
                .scrollIndicators(.never)
                .onChange(of: now) { withAnimation(.spring(response: 0.6, dampingFraction: 0.85)) { proxy.scrollTo(now ?? 0, anchor: .center) } }
                .onAppear { proxy.scrollTo(now ?? 0, anchor: .center) }
            }
        }
        .padding(.leading, 20).padding(.trailing, 80)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.2),
                                     .init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
                             startPoint: .top, endPoint: .bottom))
    }
}

/// One lyric line. state: -1 sung, 0 now, 1 coming up. Hover shows it's clickable.
struct LyricRow: View {
    let text: String
    let rtl: Bool
    let state: Int
    let seek: () -> Void
    @State private var hover = false
    var body: some View {
        Text(text)
            .font(.system(size: 32, weight: .bold))
            .opacity(state == 0 ? 1 : state < 0 ? 0.3 : 0.42)
            .multilineTextAlignment(rtl ? .trailing : .leading)
            .scaleEffect(state == 0 ? 1 : 0.97, anchor: rtl ? .trailing : .leading)
            .animation(.easeOut(duration: 0.3), value: state)
            .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white.opacity(hover ? 0.1 : 0)))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture(perform: seek)
    }
}
