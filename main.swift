import AppKit
import SwiftUI

// MARK: - Spotify bridge (AppleScript, no login or API key)

@MainActor
final class Spotify: ObservableObject {
    @Published var running = false
    @Published var playing = false
    @Published var title = ""
    @Published var artist = ""
    @Published var artURL: URL?
    @Published var position = 0.0
    @Published var duration = 1.0
    @Published var shuffling = false
    @Published var repeating = false
    @Published var volume = 50.0
    @Published var trackChangedAt = Date.distantPast
    @Published var starting = false   // launching Spotify in the background to play something
    var polledAt = Date()

    // Compiled once; runs every second. Only talks to Spotify if it's already open, so it never launches it.
    private let poll = NSAppleScript(source: """
        if application "Spotify" is running then
          tell application "Spotify"
            set t to current track
            return (player state as string) & linefeed & (name of t) & linefeed & (artist of t) & linefeed & (artwork url of t) & linefeed & (player position as string) & linefeed & ((duration of t) as string) & linefeed & (shuffling as string) & linefeed & (repeating as string) & linefeed & (sound volume as string)
          end tell
        end if
        return ""
        """)!

    init() {
        refresh()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        var err: NSDictionary?
        let out = poll.executeAndReturnError(&err).stringValue ?? ""
        let f = out.components(separatedBy: "\n")
        guard err == nil, f.count == 9 else { running = false; return }
        running = true
        playing = f[0] == "playing"
        if f[1] != title { trackChangedAt = Date() }
        title = f[1]
        artist = f[2]
        artURL = URL(string: f[3])
        // Spotify formats decimals with the system locale, e.g. "12,5" in some regions.
        position = Double(f[4].replacingOccurrences(of: ",", with: ".")) ?? 0
        duration = max(1, (Double(f[5]) ?? 1000) / 1000)
        shuffling = f[6] == "true"
        repeating = f[7] == "true"
        volume = Double(f[8]) ?? volume
        polledAt = Date()
    }

    /// Position between the once-a-second polls, so the progress bar moves smoothly.
    func livePosition(at now: Date) -> Double {
        min(duration, position + (playing ? now.timeIntervalSince(polledAt) : 0))
    }

    /// Starts Spotify in the background (hidden, no window) and plays a playlist/album/track URI.
    func start(_ uri: String, api: WebAPI) {
        guard !starting else { return }
        starting = true
        launchHidden { Task { await self.playWhenReady(uri, api: api) } }
    }

    // Spotify shows up as a Connect device a few seconds after launch; play through that (no window).
    // AppleScript is the fallback, which may flash the window.
    private func playWhenReady(_ uri: String, api: WebAPI) async {
        if !api.needsReconnect {
            for _ in 0..<16 {
                try? await Task.sleep(for: .milliseconds(500))
                refresh()
                if running, await api.play(context: uri) { break }
            }
            try? await Task.sleep(for: .milliseconds(600))
            refresh()
        }
        playWhenReady(uri, tries: 0)
    }

    /// Opens Spotify without showing it. The island does this when it starts, so playing later never has to launch it.
    func launchHidden(then done: @escaping @MainActor () -> Void = {}) {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        // Hide it the moment it finishes launching; its window otherwise flashes up.
        var token: NSObjectProtocol?
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { n in
            guard (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "com.spotify.client" else { return }
            Task { @MainActor in
                self.hideSpotify()
                if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            }
        }
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
            Task { @MainActor in
                self.hideSpotify()
                for d in [0.3, 1.0, 2.5] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.hideSpotify() } }
                done()
            }
        }
    }

    // Spotify needs a few seconds after launch before it accepts "play"; keep trying (and keep it hidden) until it plays.
    private func playWhenReady(_ uri: String, tries: Int) {
        hideSpotify()
        refresh()
        if playing || tries >= 30 {
            starting = false
            // Its window sometimes shows up a beat after playback starts.
            for d in [0.5, 1.5, 3.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.hideSpotify() } }
            return
        }
        if running { send("play track \"\(uri)\"") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.playWhenReady(uri, tries: tries + 1) }
    }

    private func hideSpotify() {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").first?.hide()
    }

    func send(_ command: String) {
        var err: NSDictionary?
        NSAppleScript(source: "tell application \"Spotify\" to \(command)")?.executeAndReturnError(&err)
        refresh()
    }
}

// MARK: - Notch geometry

struct Notch {
    var width: CGFloat
    var height: CGFloat

    /// Reads the real notch from the screen; screens without one get a drawn island of a similar size.
    init(_ screen: NSScreen) {
        let top = screen.safeAreaInsets.top
        if top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            width = screen.frame.width - l.width - r.width
            height = top
        } else {
            width = 160
            height = 30
        }
    }
}

// MARK: - UI

func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

let spring = Animation.spring(response: 0.42, dampingFraction: 0.78)

struct Artwork: View {
    let url: URL?
    let size: CGFloat
    var body: some View {
        AsyncImage(url: url) { $0.resizable().aspectRatio(contentMode: .fill) } placeholder: { Color.white.opacity(0.1) }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
    }
}

/// Little equalizer bars; they dance while playing and settle when paused.
struct Waveform: View {
    let playing: Bool
    var bars = 4
    var height: CGFloat = 14
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !playing)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<bars, id: \.self) { i in
                    let wave = (sin(t * (5 + Double(i) * 1.7) + Double(i)) + 1) / 2
                    Capsule().frame(width: 2.5, height: height * (playing ? 0.3 + 0.7 * wave : 0.2))
                }
            }
            .frame(height: height)
            .foregroundStyle(.white.opacity(0.85))
            .animation(.easeOut(duration: 0.3), value: playing)
        }
    }
}

/// Icon button that grows on hover and squishes when pressed.
struct IconButton: View {
    let symbol: String
    var size: CGFloat = 16
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size * 2.2, height: size * 2.2)
                .background(Circle().fill(.white.opacity(hover ? 0.12 : 0)))
        }
        .buttonStyle(Squish())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }
}

struct Blur: ViewModifier {
    let r: CGFloat
    func body(content: Content) -> some View { content.blur(radius: r) }
}

struct Squish: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

// MARK: - Island (tabs: music, timer, messages)

enum Tab: CaseIterable {
    case music, timer, calendar, notes, prompter, messages
    var symbol: String {
        switch self {
        case .music: return "music.note"
        case .timer: return "timer"
        case .calendar: return "calendar"
        case .notes: return "note.text"
        case .prompter: return "text.aligncenter"
        case .messages: return "message.fill"
        }
    }
}

/// Text fields in the island; while one has focus the island stays open.
enum Field { case reply, note, add, script }

struct Island: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var api: WebAPI
    @ObservedObject var timer: Pomodoro
    @ObservedObject var msgs: Messages
    @ObservedObject var agenda: Agenda
    @ObservedObject var notes: NotesStore
    @ObservedObject var prompter: Prompter
    @ObservedObject var sitting: Sitting
    let notch: Notch
    @State private var hovering = false
    @State private var tab = Tab.music
    @State private var showList = false
    @StateObject private var lyrics = Lyrics()
    @FocusState private var focus: Field?
    var typing: Bool { focus != nil }
    // Don't jump tabs under you while you use the island or read your script.
    var busy: Bool { hovering || typing || prompter.playing }

    /// Something just happened (new song, timer phase ended, message arrived): open briefly to show it.
    var peeking: Bool {
        let now = Date()
        return now.timeIntervalSince(sp.trackChangedAt) < 3
            || now.timeIntervalSince(timer.changedAt) < 5
            || now.timeIntervalSince(msgs.lastIncomingAt) < 6
    }
    // Stays open while you type a reply, so moving the mouse away doesn't eat your draft.
    // Also stays open while the teleprompter runs, so you can read without hovering.
    var expanded: Bool { hovering || typing || peeking }
    // Teleprompter running and you're not using the island: just a small script window under the camera.
    var reading: Bool { prompter.playing && !hovering && !typing }

    // Wide enough that the six tab icons fit left of the camera.
    var width: CGFloat { max(notch.width + 2 * 200, 560) }

    var body: some View {
        ZStack(alignment: .top) {
            if reading {
                ScriptScroller(p: prompter, column: 300, height: 92)
                    .padding(.horizontal, 20).padding(.top, notch.height + 4).padding(.bottom, 8)
                    .frame(width: max(notch.width + 140, 340))
                    .transition(.opacity.combined(with: .modifier(active: Blur(r: 8), identity: Blur(r: 0))))
            } else if expanded {
                full.transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top))
                    .combined(with: .modifier(active: Blur(r: 8), identity: Blur(r: 0))))
            } else {
                compact.transition(.opacity.combined(with: .modifier(active: Blur(r: 8), identity: Blur(r: 0))))
            }
        }
        .background(alignment: .top) {
            UnevenRoundedRectangle(bottomLeadingRadius: expanded ? 28 : reading ? 20 : 10,
                                   bottomTrailingRadius: expanded ? 28 : reading ? 20 : 10, style: .continuous)
                .fill(.black)
                .shadow(color: .black.opacity(expanded ? 0.45 : 0), radius: 16, y: 8)
        }
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .onHover { h in withAnimation(spring) { hovering = h } }
        .contextMenu { Button("Quit Mini Player") { NSApp.terminate(nil) } }
        .onExitCommand { focus = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in focus = nil }
        // Jump to whatever just happened, unless you're busy in the island.
        .onChange(of: sp.trackChangedAt) { if !busy { tab = .music } }
        .onChange(of: timer.changedAt) { if !busy { tab = .timer } }
        .onChange(of: msgs.lastIncomingAt) { if !busy { tab = .messages } }
        .animation(spring, value: expanded)
        .animation(spring, value: reading)
        .animation(spring, value: tab)
        .animation(spring, value: showList)
        .animation(spring, value: timer.started)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Collapsed: small wings either side of the notch

    var timerVisible: Bool { timer.started }
    var wing: CGFloat { sitting.overdue ? 56 : (sp.running || timerVisible ? 40 : 0) }

    var compact: some View {
        HStack {
            if sp.running {
                Artwork(url: sp.artURL, size: 20)
            } else if timerVisible {
                Image(systemName: "timer").font(.system(size: 12, weight: .semibold)).foregroundStyle(amber)
            }
            Spacer(minLength: 0)
            // A walk is due: visible without hovering, whatever else the wings are showing.
            if sitting.overdue {
                Image(systemName: "figure.walk").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.red)
                    .padding(.trailing, sp.running || timerVisible ? 6 : 0)
            }
            if timerVisible {
                TimelineView(.periodic(from: .now, by: 1)) { tl in
                    Text(clock(timer.left(at: tl.date).rounded(.up)))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(amber)
                }
            } else if sp.running {
                Waveform(playing: sp.playing)
            }
        }
        .padding(.horizontal, 9)
        .frame(width: notch.width + wing * 2, height: notch.height)
    }

    // MARK: Expanded

    var full: some View {
        VStack(spacing: 12) {
            Group {
                switch tab {
                case .music: MusicView(sp: sp, api: api, lyrics: lyrics, showList: $showList)
                case .timer: PomodoroView(timer: timer)
                case .calendar: CalendarView(agenda: agenda, focus: $focus)
                case .notes: NotesView(store: notes, focus: $focus)
                case .prompter: PrompterView(p: prompter, focus: $focus)
                case .messages: MessagesView(msgs: msgs, focus: $focus)
                }
            }
            .transition(.opacity.combined(with: .modifier(active: Blur(r: 6), identity: Blur(r: 0))))
        }
        .padding(.horizontal, 20)
        .padding(.top, notch.height + 8)
        .padding(.bottom, 14)
        .frame(width: width)
        .overlay(alignment: .top) { tabBar }
    }

    /// Tab switcher tucked into the notch row: left of the camera.
    var tabBar: some View {
        HStack {
            HStack(spacing: 2) {
                ForEach(Tab.allCases, id: \.self) { t in
                    Button { tab = t } label: {
                        Image(systemName: t.symbol).font(.system(size: 11, weight: .semibold))
                            .frame(width: 28, height: 22)
                            .foregroundStyle(tab == t ? .white : .white.opacity(0.45))
                            .background(Capsule().fill(.white.opacity(tab == t ? 0.16 : 0)))
                            .overlay(alignment: .topTrailing) {
                                // Unread dot on Messages when something arrived while you were elsewhere.
                                if t == .messages && tab != .messages && Date().timeIntervalSince(msgs.lastIncomingAt) < 300 {
                                    Circle().fill(.blue).frame(width: 6, height: 6).offset(x: -3, y: 2)
                                }
                            }
                    }
                    .buttonStyle(Squish())
                }
            }
            Spacer()
            SittingPill(sitting: sitting)
        }
        .padding(.horizontal, 16)
        .frame(width: width, height: notch.height)
    }
}

/// Sitting progress, in the notch row right of the camera so it shows whichever tab you're on.
struct SittingPill: View {
    @ObservedObject var sitting: Sitting
    var tint: Color { sitting.overdue ? .red : amber }

    var body: some View {
        if let m = sitting.minutes {
            Button { sitting.reset() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "figure.walk").font(.system(size: 10, weight: .semibold)).foregroundStyle(tint)
                    Capsule().fill(.white.opacity(0.12))
                        .overlay(alignment: .leading) {
                            GeometryReader { g in
                                Capsule().fill(tint).frame(width: g.size.width * sitting.fraction)
                            }
                        }
                        .frame(width: 46, height: 4)
                    Text("\(m)m").font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(Squish())
            .help("\(m) of \(sitting.limit) sitting minutes · click when you've stood up and moved")
        }
    }
}

// MARK: - Music tab

struct MusicView: View {
    @ObservedObject var sp: Spotify
    @ObservedObject var api: WebAPI
    @ObservedObject var lyrics: Lyrics
    @Binding var showList: Bool
    @State private var showPlaylists = false

    var body: some View {
        if !sp.running {
            library
        } else {
            player.onChange(of: sp.title) { if showList { Task { await api.loadList() } } }
        }
    }

    var player: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Artwork(url: sp.artURL, size: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text(sp.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Text(sp.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.55)).lineLimit(1)
                }
                Spacer(minLength: 8)
                Waveform(playing: sp.playing, bars: 5, height: 18)
            }

            TimelineView(.animation(minimumInterval: 0.25, paused: !sp.playing)) { tl in
                let pos = sp.livePosition(at: tl.date)
                HStack(spacing: 8) {
                    Text(clock(pos)).frame(width: 34, alignment: .leading)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.18))
                            Capsule().fill(.white).frame(width: g.size.width * pos / sp.duration)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { p in sp.send("set player position to \(Int(p.x / g.size.width * sp.duration))") }
                    }
                    .frame(height: 4)
                    Text("-" + clock(sp.duration - pos)).frame(width: 34, alignment: .trailing)
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.55))
            }

            HStack(spacing: 26) {
                IconButton(symbol: "backward.fill", size: 15) { sp.send("previous track") }
                IconButton(symbol: sp.playing ? "pause.fill" : "play.fill", size: 22) { sp.send("playpause") }
                IconButton(symbol: "forward.fill", size: 15) { sp.send("next track") }
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) { VolumeSlider(sp: sp).frame(width: 110) }
            .overlay(alignment: .trailing) {
                HStack(spacing: 14) {
                    IconButton(symbol: "quote.bubble.fill", size: 13) { LyricsScreen.show(sp: sp, lyrics: lyrics) }
                        .opacity(0.6)
                    IconButton(symbol: "square.stack.fill", size: 13) {
                        showPlaylists.toggle()
                        if showPlaylists { showList = false; Task { await api.loadPlaylists() } }
                    }
                    .opacity(showPlaylists ? 1 : 0.6)
                    IconButton(symbol: "list.bullet", size: 13) {
                        showList.toggle()
                        if showList { showPlaylists = false; Task { await api.loadList() } }
                    }
                    .opacity(showList ? 1 : 0.6)
                }
            }

            if showList { list.transition(.opacity.combined(with: .move(edge: .top))) }
            if showPlaylists {
                playlistList { p in
                    play(Song(id: p.id, name: p.name, artist: "", art: nil), context: nil)
                    showPlaylists = false
                }
                .frame(height: 200)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// Spotify is closed: pick one of your playlists and it starts playing in the background.
    @ViewBuilder var library: some View {
        if !api.signedIn {
            VStack(spacing: 8) {
                Text("Connect Spotify to play your playlists from here.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                Button("Connect Spotify") { api.signIn() }.buttonStyle(.borderedProminent).tint(.green)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else {
            playlistList { sp.start($0.id, api: api) }
                .frame(height: 230)
                .task { if api.playlists.isEmpty { await api.loadPlaylists() } }
        }
    }

    /// Your playlists; `pick` plays one.
    func playlistList(pick: @escaping (Song) -> Void) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("YOUR PLAYLISTS").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
                    Spacer()
                    if api.needsReconnect {
                        Button("Reconnect to play without Spotify popping up") { api.signIn() }
                            .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(.green)
                    }
                    if sp.starting {
                        ProgressView().controlSize(.mini)
                        Text("Starting Spotify…").font(.system(size: 10)).foregroundStyle(.green)
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(api.playlists) { p in SongRow(song: p, current: false) { pick(p) } }
                        if api.playlists.isEmpty {
                            Text(api.error ?? "Loading your playlists…").font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                                .padding(.top, 10)
                        }
                    }
                }
                .scrollIndicators(.never)
                .disabled(sp.starting)
            }
    }

    @ViewBuilder var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !api.signedIn {
                Spacer()
                Text("Connect Spotify to see your playlist and queue.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity)
                Button("Connect Spotify") { api.signIn() }
                    .buttonStyle(.borderedProminent).tint(.green)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                Text(api.listTitle.uppercased())
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.45))
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(api.songs) { s in SongRow(song: s, current: s.name == sp.title) { play(s) } }
                    }
                }
                .scrollIndicators(.never)
                if api.songs.isEmpty && api.error == nil {
                    Text("Nothing here yet.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                }
            }
            if let e = api.error {
                Text(e).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2)
            }
        }
        .frame(height: 230)
    }

    /// Plays inside the playlist/album, so next/previous keep following it. Works without Spotify Premium.
    func play(_ s: Song) { play(s, context: api.contextURI) }

    /// Plays a track (inside a playlist/album when given) or a whole playlist URI, keeping Spotify out of sight.
    func play(_ s: Song, context: String?) {
        let isTrack = s.id.hasPrefix("spotify:track:")
        Task {
            if await api.play(context: isTrack ? context : s.id, track: isTrack ? s.id : nil) {
                try? await Task.sleep(for: .milliseconds(500))
                sp.refresh()
            } else {
                appleScriptPlay(s, context: context)
            }
        }
    }

    private func appleScriptPlay(_ s: Song, context: String?) {
        let wasFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.spotify.client"
        if let ctx = context {
            sp.send("play track \"\(s.id)\" in context \"\(ctx)\"")
        } else {
            sp.send("play track \"\(s.id)\"")
        }
        // Spotify brings its window forward on "play track"; hide it again so focus returns to your app.
        // It keeps playing while hidden. Checked twice because Spotify sometimes activates a beat late.
        guard !wasFront else { return }
        for delay in [0.3, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if let spotify = NSWorkspace.shared.frontmostApplication, spotify.bundleIdentifier == "com.spotify.client" {
                    spotify.hide()
                }
            }
        }
    }
}

struct SongRow: View {
    let song: Song
    let current: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Artwork(url: song.art, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(song.name).font(.system(size: 12, weight: current ? .bold : .medium))
                        .foregroundStyle(current ? .green : .white).lineLimit(1)
                    Text(song.artist).font(.system(size: 10)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                Spacer()
                if current { Image(systemName: "speaker.wave.2.fill").font(.system(size: 10)).foregroundStyle(.green) }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(hover ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}


// MARK: - Floating panel

/// Can take keyboard focus (for typing replies) without activating the app or stealing focus on plain clicks.
final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var panel: NSPanel!
    let api = WebAPI()

    /// Spotify's sign-in page redirects to miniplayer://callback, which macOS routes here.
    func application(_ application: NSApplication, open urls: [URL]) {
        urls.filter { $0.scheme == "miniplayer" }.forEach(api.handleCallback)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        // Cmd+V/C/X/A/Z reach text fields through the Edit menu; a menu-bar-less app still needs one (it's never shown).
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"),
                                     ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key) // capital Z = Cmd+Shift+Z
        }
        let editItem = NSMenuItem()
        editItem.submenu = edit
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu!.addItem(editItem)

        // Prefer the screen with a notch (the MacBook's own display); otherwise the main screen.
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main!
        let size = NSSize(width: 680, height: 520) // room for the largest card plus its shadow

        // Non-activating: clicking the island never steals focus from the app you're using.
        panel = IslandPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.becomesKeyOnlyIfNeeded = true // only the reply field takes keyboard focus
        panel.level = .statusBar // above the menu bar, so it can sit in the notch
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.sharingType = .none // left out of screen shares and recordings (the teleprompter relies on this)
        // shortcut: fixed-size window; its transparent part passes clicks through. Resize to content if that ever misbehaves.
        // Keep Spotify running in the background (hidden) so picking music later never has to open it on screen.
        let spotify = Spotify()
        if !spotify.running { spotify.launchHidden() }
        panel.contentView = NSHostingView(rootView: Island(sp: spotify, api: api, timer: Pomodoro(),
                                                           msgs: Messages(), agenda: Agenda(), notes: NotesStore(), prompter: Prompter(),
                                                           sitting: Sitting(), notch: Notch(screen)))

        // Flush with the very top edge, centred on the notch.
        let f = screen.frame
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height))
        panel.orderFrontRegardless()
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() } // top-level code runs on the main thread
app.delegate = delegate
app.setActivationPolicy(.accessory) // no Dock icon; right-click the island to quit
app.run()

/// Spotify's own volume (not the Mac's). Speaker icon mutes / unmutes.
struct VolumeSlider: View {
    @ObservedObject var sp: Spotify
    @State private var beforeMute = 50.0

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if sp.volume > 0 { beforeMute = sp.volume; set(0) } else { set(max(beforeMute, 10)) }
            } label: {
                Image(systemName: sp.volume == 0 ? "speaker.slash.fill" : sp.volume < 50 ? "speaker.wave.1.fill" : "speaker.wave.3.fill")
                    .font(.system(size: 10)).frame(width: 16).opacity(0.7)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(Squish())
            Slider(value: Binding(get: { sp.volume }, set: set), in: 0...100).controlSize(.mini).tint(.white)
        }
    }

    private func set(_ v: Double) {
        sp.volume = v
        sp.send("set sound volume to \(Int(v.rounded()))")
    }
}
