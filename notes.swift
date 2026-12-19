import AppKit
import SwiftUI
import WebKit

// Browse your Apple Notes folders, open a note and edit it in the island. Everything goes through AppleScript.
//
// Apple Notes only lets other apps replace a note's whole body as simple HTML, which would wipe checklists,
// images, tables and text formatting. So only plain notes (paragraphs plus the title) are editable here;
// anything richer opens read-only, with a button to edit it in Notes.

struct NoteFolder: Identifiable, Hashable {
    let id: String
    let name: String
}

struct NoteItem: Identifiable, Equatable {
    let id: String
    let name: String
    let modified: Date
}

@MainActor
final class NotesStore: ObservableObject {
    @Published var folders: [NoteFolder] = []
    @Published var folder: NoteFolder?
    @Published var notes: [NoteItem] = []
    @Published var open: NoteItem?
    @Published var text = ""
    @Published var html = ""                  // the note as Notes stores it, for showing formatting and pictures
    @Published var editable = true
    @Published var readOnlyReason = ""
    @Published var status = ""

    private var lastSaved = ""
    private var modifiedAt: Date?
    private var titleIsHeading = true
    private var saveTask: Task<Void, Never>?

    // MARK: Browsing

    func refresh() {
        guard let d = Self.run("get {id, name} of every folder"), d.numberOfItems == 2 else {
            status = "Couldn't reach Apple Notes"
            return
        }
        let ids = d.atIndex(1)!.strings, names = d.atIndex(2)!.strings
        folders = zip(ids, names).map(NoteFolder.init).filter { $0.name != "Recently Deleted" }
        if folder == nil || !folders.contains(folder!) {
            folder = folders.first { $0.name == "Notes" } ?? folders.first
        }
        status = ""
        loadNotes()
    }

    func choose(_ f: NoteFolder) {
        folder = f
        loadNotes()
    }

    func loadNotes() {
        guard let f = folder,
              let d = Self.run("get {id, name, modification date} of every note of folder id \(Self.quote(f.id))"),
              d.numberOfItems == 3 else { notes = []; return }
        let ids = d.atIndex(1)!.strings, names = d.atIndex(2)!.strings
        let dates = d.atIndex(3)!.items.map { $0.dateValue ?? .distantPast }
        notes = (0..<min(ids.count, names.count, dates.count))
            .map { NoteItem(id: ids[$0], name: names[$0], modified: dates[$0]) }
            .sorted { $0.modified > $1.modified }
            .prefix(80).map { $0 }
    }

    // MARK: Opening

    func openNote(_ n: NoteItem) {
        let q = Self.quote(n.id)
        guard let locked = Self.run("get password protected of note id \(q)") else { status = "Couldn't open note"; return }
        open = n
        if locked.booleanValue {
            text = ""
            html = ""
            setReadOnly("This note is locked. Open it in Notes to unlock and edit it.")
            return
        }
        guard let d = Self.run("get {body, plaintext, modification date, count of attachments} of note id \(q)"),
              d.numberOfItems == 4 else { status = "Couldn't open note"; return }
        let html = d.atIndex(1)!.stringValue ?? ""
        self.html = html
        text = d.atIndex(2)!.stringValue ?? ""
        modifiedAt = d.atIndex(3)!.dateValue
        lastSaved = text
        titleIsHeading = html.range(of: #"^\s*<div[^>]*>\s*<h1"#, options: .regularExpression) != nil

        if d.atIndex(4)!.int32Value > 0 || !Self.isPlain(html) {
            setReadOnly("Formatted note: view here, edit in Notes so nothing gets lost.")
        } else {
            editable = true
            readOnlyReason = ""
            status = ""
        }
    }

    private func setReadOnly(_ reason: String) {
        editable = false
        readOnlyReason = reason
        status = ""
    }

    func close() {
        if saveTask != nil { saveTask?.cancel(); save() } // don't drop the last second of typing
        open = nil
        loadNotes()
    }

    func newNote() {
        guard let f = folder,
              let id = Self.run("get id of (make new note at folder id \(Self.quote(f.id)) with properties {body:\"<div><h1>New Note</h1></div>\"})")?.stringValue
        else { status = "Couldn't create a note"; return }
        openNote(NoteItem(id: id, name: "New Note", modified: Date()))
    }

    func openInNotes() {
        if let n = open { _ = Self.run("show note id \(Self.quote(n.id))", keepHidden: false) }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Notes.app"))
    }

    // MARK: Saving

    /// Saves a second after you stop typing.
    func edited() {
        guard editable, open != nil, text != lastSaved else { return }
        status = "Editing…"
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    private func save() {
        saveTask = nil
        guard editable, let n = open, text != lastSaved else { return }
        let q = Self.quote(n.id)
        // If the note changed elsewhere (your phone, the Notes app) since we opened it, don't overwrite it.
        let current = Self.run("get modification date of note id \(q)")?.dateValue
        if let current, let modifiedAt, abs(current.timeIntervalSince(modifiedAt)) > 1 {
            status = "Changed in Notes since you opened it. Copy your text, then reopen the note."
            return
        }
        let lines = text.components(separatedBy: "\n")
        let title = lines.first.map(Self.htmlEscape) ?? ""
        let html = (titleIsHeading ? "<div><h1>\(title)</h1></div>" : "<div>\(title)</div>")
            + lines.dropFirst().map { "<div>\($0.isEmpty ? "<br>" : Self.htmlEscape($0))</div>" }.joined()
        guard Self.run("set body of note id \(q) to \(Self.quote(html))") != nil else {
            status = "Couldn't save; your text is still here"
            return
        }
        lastSaved = text
        modifiedAt = Self.run("get modification date of note id \(q)")?.dateValue
        status = "Saved"
    }

    // MARK: Helpers

    /// Only divs, line breaks and the title heading: the shapes this island can write back without losing anything.
    private static func isPlain(_ html: String) -> Bool {
        let tags = try! NSRegularExpression(pattern: #"</?([a-zA-Z0-9]+)"#)
        let allowed: Set<String> = ["div", "br", "h1"]
        return tags.matches(in: html, range: NSRange(html.startIndex..., in: html)).allSatisfy {
            allowed.contains((html as NSString).substring(with: $0.range(at: 1)).lowercased())
        }
    }

    /// Runs a script inside `tell application "Notes"`. If that had to launch Notes, it's hidden again afterwards.
    // shortcut: runs on the main thread, so a huge folder can stall the island briefly; move to a background queue if that bites.
    private static func run(_ body: String, keepHidden: Bool = true) -> NSAppleEventDescriptor? {
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").isEmpty
        var err: NSDictionary?
        let result = NSAppleScript(source: "tell application \"Notes\"\n\(body)\nend tell")?.executeAndReturnError(&err)
        if keepHidden && !wasRunning {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Notes").first?.hide()
        }
        return err == nil ? result : nil
    }

    /// An AppleScript string literal, escaped so note text or ids can't break out of it.
    private static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}

extension NSAppleEventDescriptor {
    var items: [NSAppleEventDescriptor] { numberOfItems < 1 ? [] : (1...numberOfItems).compactMap { atIndex($0) } }
    var strings: [String] { items.map { $0.stringValue ?? "" } }
}

// MARK: - View

struct NotesView: View {
    @ObservedObject var store: NotesStore
    var focus: FocusState<Field?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let n = store.open { editor(n) } else { browser }
        }
        .frame(height: 200, alignment: .top)
        .onAppear { if store.open == nil { store.refresh() } }
        .animation(spring, value: store.open)
    }

    var browser: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(store.folders) { f in Button(f.name) { store.choose(f) } }
                } label: {
                    Label(store.folder?.name ?? "Folders", systemImage: "folder.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.yellow)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(.yellow.opacity(0.18)))
                Spacer()
                Text(store.status).font(.system(size: 10)).foregroundStyle(.orange)
                RoundButton(symbol: "square.and.pencil", tint: .yellow) { store.newNote() }
                    .scaleEffect(0.75).frame(width: 28, height: 28)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.notes) { n in NoteRow(note: n) { store.openNote(n) } }
                    if store.notes.isEmpty {
                        Text("No notes in this folder.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                            .padding(.top, 10)
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .transition(.opacity)
    }

    func editor(_ n: NoteItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { store.close() } label: {
                    Label(store.folder?.name ?? "Notes", systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.yellow)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(Capsule().fill(.yellow.opacity(0.18)))
                }
                .buttonStyle(Squish())
                Spacer()
                Text(store.status.isEmpty ? n.modified.formatted(date: .abbreviated, time: .shortened) : store.status)
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                RoundButton(symbol: "arrow.up.forward.app", tint: .white) { store.openInNotes() }
                    .scaleEffect(0.75).frame(width: 28, height: 28)
            }
            if store.editable {
                TextEditor(text: $store.text)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .focused(focus, equals: .note)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.06)))
                    .onChange(of: store.text) { store.edited() }
            } else {
                Text(store.readOnlyReason).font(.system(size: 10)).foregroundStyle(.yellow.opacity(0.8))
                NoteWebView(html: store.html.isEmpty ? NotesStore.htmlEscape(store.text) : store.html)
                    .padding(6)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.white.opacity(0.06)))
            }
        }
        .transition(.opacity)
    }
}

struct NoteRow: View {
    let note: NoteItem
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack {
                Text(note.name.isEmpty ? "Untitled" : note.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(note.modified.formatted(.relative(presentation: .named)))
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(hover ? 0.1 : 0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Shows a note's own HTML (headings, bold, lists, tables, pictures) styled like the island. Read-only.
struct NoteWebView: NSViewRepresentable {
    let html: String

    // Island look: transparent, white text, system font; pictures fit the width.
    private static let css = """
        <meta name="viewport" content="width=device-width">
        <style>
        html, body { background: transparent; color: rgba(255,255,255,.92); margin: 0;
                     font: 13px -apple-system, system-ui; line-height: 1.4; -webkit-user-select: text; }
        h1 { font-size: 20px; margin: 0 0 6px; } h2 { font-size: 16px; } h3 { font-size: 14px; }
        img { max-width: 100%; height: auto; border-radius: 8px; margin: 4px 0; }
        a { color: #ffd60a; }
        table { border-collapse: collapse; } td, th { border: 1px solid rgba(255,255,255,.2); padding: 3px 6px; }
        ul, ol { padding-left: 20px; } blockquote { border-left: 3px solid #ffd60a; margin-left: 0; padding-left: 8px; }
        </style>
        """

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false // a note is content, never code
        let web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = context.coordinator
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        guard context.coordinator.shown != html else { return } // reloading would jump back to the top
        context.coordinator.shown = html
        web.loadHTMLString(Self.css + html, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var shown = ""
        /// Clicked links open in your browser instead of replacing the note.
        func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}
