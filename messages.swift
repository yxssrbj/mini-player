import AppKit
import Contacts
import SQLite3
import SwiftUI
import UniformTypeIdentifiers

// Reads ~/Library/Messages/chat.db (read-only; needs Full Disk Access) and replies through the Messages app (AppleScript).

struct Msg: Identifiable, Equatable {
    let id: Int64
    let text: String
    let fromMe: Bool
    let sender: String      // phone/email of whoever sent it
    let chat: String        // chat guid, used to reply to the right conversation
    let chatName: String    // group name, or empty for 1:1 chats
    let date: Date
}

@MainActor
final class Messages: ObservableObject {
    @Published var access = true
    @Published var recent: [Msg] = []            // oldest → newest, last ~60
    @Published var selectedChat: String?
    @Published var lastIncomingAt = Date.distantPast
    @Published var sendError: String?
    // Kept here, not in the view, so a half-written reply survives the island closing (e.g. while the file picker is open).
    @Published var draft = ""
    @Published var attachments: [URL] = []
    @Published var replyTo: Msg?                 // the message you're answering; quoted above your reply
    @Published var contactsAllowed = CNContactStore.authorizationStatus(for: .contacts) == .authorized

    private var db: OpaquePointer?
    private var lastID: Int64 = 0
    private var people: [String: (name: String, photo: NSImage?)] = [:]
    private let contacts = CNContactStore()

    init() {
        load()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        contacts.requestAccess(for: .contacts) { ok, _ in
            Task { @MainActor in
                // Names looked up before access was granted were only phone numbers; look them up again.
                self.people = [:]
                self.digitIndex = nil
                self.contactsAllowed = ok
            }
        }
        Self.clearOldOutbox()
    }

    /// Conversations, most recent first.
    var chats: [Msg] {
        var seen = Set<String>()
        return recent.reversed().filter { seen.insert($0.chat).inserted }
    }

    func thread(_ chat: String) -> [Msg] { Array(recent.filter { $0.chat == chat }.suffix(4)) }

    // MARK: Database

    private func load() {
        sqlite3_close(db) // retrying after a failed attempt
        db = nil
        access = true
        let path = NSHomeDirectory() + "/Library/Messages/chat.db"
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { access = false; return }
        // Start a little back in history so the tab isn't empty, without treating old texts as new.
        let rows = query(after: maxID() - 60)
        guard access else { return }
        recent = rows
        lastID = rows.last?.id ?? lastID
        selectedChat = rows.last { !$0.fromMe }?.chat ?? rows.last?.chat
    }

    private func poll() {
        // No access yet: try again, so granting Full Disk Access takes effect without restarting the island.
        guard access, db != nil else { load(); return }
        let new = query(after: lastID)
        guard !new.isEmpty else { return }
        lastID = new.last!.id
        recent = Array((recent + new).suffix(60))
        if let incoming = new.last(where: { !$0.fromMe }) {
            selectedChat = incoming.chat
            lastIncomingAt = Date()
        }
    }

    private func maxID() -> Int64 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        // Without Full Disk Access the file opens but every query fails with "authorization denied".
        guard sqlite3_prepare_v2(db, "SELECT MAX(ROWID) FROM message", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { access = false; return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private func query(after id: Int64) -> [Msg] {
        let sql = """
            SELECT m.ROWID, m.text, m.attributedBody, m.is_from_me, IFNULL(h.id, ''), c.guid, IFNULL(c.display_name, ''), m.date
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            JOIN chat c ON c.ROWID = cmj.chat_id
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.ROWID > ? AND m.item_type = 0
            ORDER BY m.ROWID LIMIT 100
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { access = false; return [] }
        sqlite3_bind_int64(stmt, 1, id)
        var out: [Msg] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let text = Self.string(stmt, 1) ?? Self.attributedText(stmt, 2) ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue } // reactions, attachments only
            out.append(Msg(id: sqlite3_column_int64(stmt, 0), text: text.replacingOccurrences(of: "\u{FFFC}", with: "📎"),
                           fromMe: sqlite3_column_int(stmt, 3) == 1,
                           sender: Self.string(stmt, 4) ?? "", chat: Self.string(stmt, 5) ?? "",
                           chatName: Self.string(stmt, 6) ?? "",
                           // Stored as nanoseconds since 2001-01-01.
                           date: Date(timeIntervalSinceReferenceDate: Double(sqlite3_column_int64(stmt, 7)) / 1e9)))
        }
        return out
    }

    private static func string(_ s: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(s, i).map { String(cString: $0) }
    }

    /// Newer macOS often leaves `text` empty and stores the message as an archived NSAttributedString.
    private static func attributedText(_ s: OpaquePointer?, _ i: Int32) -> String? {
        guard let bytes = sqlite3_column_blob(s, i) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, i)))
        return (NSUnarchiver.unarchiveObject(with: data) as? NSAttributedString)?.string
    }

    // MARK: Names

    /// Contact name and photo for a phone number or email. Falls back to the number itself, with no photo.
    private func person(_ handle: String) -> (name: String, photo: NSImage?) {
        if let p = people[handle] { return p }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                    CNContactThumbnailImageDataKey] as [CNKeyDescriptor]
        let predicate = handle.contains("@") ? CNContact.predicateForContacts(matchingEmailAddress: handle)
                                             : CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: handle))
        let c = (try? contacts.unifiedContacts(matching: predicate, keysToFetch: keys))?.first ?? byDigits(handle)
        let full = c.map { "\($0.givenName) \($0.familyName)".trimmingCharacters(in: .whitespaces) } ?? ""
        let name = [full, c?.nickname ?? "", c?.organizationName ?? ""].first { !$0.isEmpty } ?? handle
        let p = (name, c?.thumbnailImageData.flatMap(NSImage.init(data:)))
        if contactsAllowed { people[handle] = p } // before access is granted, don't remember the bare number
        return p
    }

    /// Contacts indexed by the last 9 digits of each phone number, built once. Catches numbers saved without the
    /// country code (or with a different one) that Apple's own matching misses, e.g. "0555 12 34 56" vs "+213 555 12 34 56".
    private var digitIndex: [String: CNContact]?

    private func byDigits(_ handle: String) -> CNContact? {
        let tail = Self.digitTail(handle)
        guard tail.count >= 7, contactsAllowed else { return nil }
        if digitIndex == nil {
            var index: [String: CNContact] = [:]
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactOrganizationNameKey,
                        CNContactThumbnailImageDataKey, CNContactPhoneNumbersKey] as [CNKeyDescriptor]
            try? contacts.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                for n in c.phoneNumbers { index[Self.digitTail(n.value.stringValue)] = c }
            }
            digitIndex = index
        }
        return digitIndex?[tail]
    }

    static func digitTail(_ s: String) -> String { String(s.filter(\.isNumber).suffix(9)) }

    func name(_ handle: String) -> String { person(handle).name }
    func photo(_ handle: String) -> NSImage? { person(handle).photo }

    /// The other person in a 1:1 chat (their number or email).
    func handle(of m: Msg) -> String {
        recent.last { $0.chat == m.chat && !$0.fromMe }?.sender ?? m.chat.components(separatedBy: ";").last ?? ""
    }

    func title(of m: Msg) -> String { m.chatName.isEmpty ? name(handle(of: m)) : m.chatName }

    func openContactsPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!)
    }

    // MARK: Sending

    func send(_ text: String) {
        guard let chat = selectedChat, !text.isEmpty else { return }
        // Messages can't be scripted to make a real threaded reply, so the reply quotes the message it answers.
        let body = replyTo.map { "\(Self.quote($0.text))\n\(text)" } ?? text
        runSend("\"\(Self.esc(body))\"", to: chat)
        if sendError == nil { replyTo = nil }
    }

    /// "“first 80 characters…”", on one line.
    static func quote(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return "“" + (flat.count > 80 ? flat.prefix(80) + "…" : flat) + "”"
    }

    /// Sends an image. Messages can only read files from places like your Pictures folder, so each image is
    /// copied into ~/Pictures/Mini Player Sent first (copies older than a day are cleared out on launch).
    func sendImage(_ source: URL) {
        guard let chat = selectedChat else { return }
        do {
            try FileManager.default.createDirectory(at: Self.outbox, withIntermediateDirectories: true)
            let copy = Self.outbox.appendingPathComponent("\(UUID().uuidString.prefix(8))-\(source.lastPathComponent)")
            try FileManager.default.copyItem(at: source, to: copy)
            runSend("(POSIX file \"\(Self.esc(copy.path))\")", to: chat)
        } catch {
            sendError = "Couldn't prepare the image: \(error.localizedDescription)"
        }
    }

    private func runSend(_ what: String, to chat: String) {
        var err: NSDictionary?
        NSAppleScript(source: "tell application \"Messages\" to send \(what) to chat id \"\(Self.esc(chat))\"")?
            .executeAndReturnError(&err)
        sendError = err.map { "Couldn't send: \($0[NSAppleScript.errorMessage] ?? "unknown error")" }
        poll()
    }

    // Escape for an AppleScript string literal so quotes in your message or file name can't break out of it.
    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    static let outbox = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Mini Player Sent")

    /// Pasted images have no file yet, so they're saved as PNGs in a temporary folder before sending.
    static func writePNG(_ image: NSImage) -> URL? {
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pasted \(Date().formatted(.iso8601.time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")).png")
        return (try? png.write(to: url)) != nil ? url : nil
    }

    private static func clearOldOutbox() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for f in files where ((try? f.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantFuture) < Date().addingTimeInterval(-86_400) {
            try? fm.removeItem(at: f)
        }
    }

    func openFullDiskAccess() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }
}

struct MessagesView: View {
    @ObservedObject var msgs: Messages
    var focus: FocusState<Field?>.Binding

    var body: some View {
        if !msgs.access {
            VStack(spacing: 8) {
                Text("Allow Full Disk Access so the island can read your messages.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).multilineTextAlignment(.center)
                Button("Open Privacy Settings") { msgs.openFullDiskAccess() }.buttonStyle(.borderedProminent)
                Text("Add Mini Player, then quit and reopen it.").font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
        } else if let chat = msgs.selectedChat, let head = msgs.recent.last(where: { $0.chat == chat }) {
            VStack(alignment: .leading, spacing: 8) {
                // Recent conversations; click one to reply to it.
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(msgs.chats.prefix(6)) { m in
                            Button {
                                if msgs.selectedChat != m.chat { msgs.replyTo = nil }
                                msgs.selectedChat = m.chat
                            } label: {
                                HStack(spacing: 5) {
                                    Avatar(photo: m.chatName.isEmpty ? msgs.photo(msgs.handle(of: m)) : nil,
                                           name: msgs.title(of: m), group: !m.chatName.isEmpty, size: 16)
                                    Text(msgs.title(of: m)).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                }
                                    .padding(.leading, 3).padding(.trailing, 10).frame(height: 22)
                                    .foregroundStyle(m.chat == chat ? .black : .white.opacity(0.7))
                                    .background(Capsule().fill(m.chat == chat ? .white : .white.opacity(0.1)))
                            }
                            .buttonStyle(Squish())
                        }
                    }
                }
                .scrollIndicators(.never)

                if !msgs.contactsAllowed {
                    Button("Allow Contacts to see names and photos") { msgs.openContactsPrivacy() }
                        .buttonStyle(.plain).font(.system(size: 10, weight: .semibold)).foregroundStyle(.blue)
                }

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(msgs.thread(chat)) { m in
                        Bubble(msg: m, msgs: msgs, group: !head.chatName.isEmpty) {
                            withAnimation(spring) { msgs.replyTo = m }
                            focus.wrappedValue = .reply
                        }
                    }
                }

                if let r = msgs.replyTo {
                    HStack(spacing: 6) {
                        Capsule().fill(.blue).frame(width: 3, height: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Replying to \(r.fromMe ? "yourself" : msgs.name(r.sender))")
                                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.blue)
                            Text(r.text).font(.system(size: 11)).opacity(0.6).lineLimit(1)
                        }
                        Spacer()
                        Button { withAnimation(spring) { msgs.replyTo = nil } } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 13)).opacity(0.5)
                        }
                        .buttonStyle(.plain)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if !msgs.attachments.isEmpty { attachmentStrip }

                HStack(spacing: 8) {
                    Button(action: pickImages) {
                        Image(systemName: "paperclip").font(.system(size: 12, weight: .semibold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(.white.opacity(0.1)))
                    }
                    .buttonStyle(Squish())
                    TextField(msgs.attachments.isEmpty ? "iMessage…" : "Add a message (optional)", text: $msgs.draft)
                        .textFieldStyle(.plain).font(.system(size: 12))
                        .focused(focus, equals: .reply)
                        .onSubmit(send)
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(Capsule().fill(.white.opacity(0.1)))
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canSend ? .blue : .white.opacity(0.1)))
                    }
                    .buttonStyle(Squish()).disabled(!canSend)
                }
                if let e = msgs.sendError { Text(e).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(2) }
            }
            // Drop images from Finder, Photos or a browser onto the conversation.
            .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in
                load(providers)
                return true
            }
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 14).stroke(.blue, style: StrokeStyle(lineWidth: 2, dash: [6]))
                }
            }
            .onAppear(perform: installPasteMonitor)
            .onDisappear { pasteMonitor.map(NSEvent.removeMonitor); pasteMonitor = nil }
        } else {
            Text("No recent messages.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                .frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }

    private var canSend: Bool { !msgs.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !msgs.attachments.isEmpty }

    private func send() {
        let text = msgs.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Images first, then the text, like Messages does. Stop at the first failure and keep the rest.
        while let image = msgs.attachments.first {
            msgs.sendImage(image)
            guard msgs.sendError == nil else { return }
            msgs.attachments.removeFirst()
        }
        guard !text.isEmpty else { return }
        msgs.send(text)
        if msgs.sendError == nil { msgs.draft = "" }  // keep the text if it failed, so nothing is lost
    }

    // MARK: Attachments

    @State private var dropTargeted = false
    @State private var pasteMonitor: Any?

    private static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "tiff", "webp", "bmp"]

    private func add(_ url: URL) {
        guard Self.imageTypes.contains(url.pathExtension.lowercased()), !msgs.attachments.contains(url) else { return }
        withAnimation(spring) { msgs.attachments.append(url) }
    }

    var attachmentStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(msgs.attachments, id: \.self) { url in
                    Group {
                        if let img = NSImage(contentsOf: url) {
                            Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Color.white.opacity(0.1)
                        }
                    }
                    .frame(width: 54, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        Button { withAnimation(spring) { msgs.attachments.removeAll { $0 == url } } } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                                .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                        }
                        .buttonStyle(.plain).offset(x: 4, y: -4)
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.top, 4).padding(.trailing, 4)
        }
        .scrollIndicators(.never)
    }

    private func pickImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        NSApp.activate() // the file picker needs the app in front
        if panel.runModal() == .OK { panel.urls.forEach(add) }
    }

    /// Cmd+V in the reply box: if the clipboard holds an image (a screenshot, or a copied image file), attach it.
    /// Plain text pastes go through to the text field as usual.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v", focus.wrappedValue == .reply else { return event }
            let pb = NSPasteboard.general
            if let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
               files.contains(where: { Self.imageTypes.contains($0.pathExtension.lowercased()) }) {
                files.forEach(add)
                return nil
            }
            if pb.canReadObject(forClasses: [NSImage.self], options: nil),
               let image = NSImage(pasteboard: pb), let url = Messages.writePNG(image) {
                add(url)
                return nil
            }
            return event
        }
    }

    private func load(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { add(url) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                _ = p.loadObject(ofClass: NSImage.self) { img, _ in
                    guard let img = img as? NSImage else { return }
                    DispatchQueue.main.async { if let url = Messages.writePNG(img) { add(url) } }
                }
            }
        }
    }
}

/// One message bubble. Incoming ones show the sender's photo; hover any bubble to reply to it.
struct Bubble: View {
    let msg: Msg
    @ObservedObject var msgs: Messages
    let group: Bool
    let reply: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if msg.fromMe { Spacer(minLength: 40); replyButton }
            if !msg.fromMe {
                Avatar(photo: msgs.photo(msg.sender), name: msgs.name(msg.sender), group: false, size: 20)
            }
            VStack(alignment: .leading, spacing: 1) {
                if !msg.fromMe && group {
                    Text(msgs.name(msg.sender)).font(.system(size: 9, weight: .semibold)).opacity(0.6)
                }
                Text(msg.text).font(.system(size: 12)).lineLimit(3)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(msg.fromMe ? Color.blue : .white.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(msgs.replyTo == msg ? 0.7 : 0), lineWidth: 1.5))
            if !msg.fromMe { replyButton; Spacer(minLength: 40) }
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }

    var replyButton: some View {
        Button(action: reply) {
            Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 10))
                .frame(width: 22, height: 22).background(Circle().fill(.white.opacity(0.12)))
        }
        .buttonStyle(Squish())
        .opacity(hover ? 1 : 0)
        .help("Reply to this message")
    }
}

/// Contact photo, or initials / a person icon when there's none.
struct Avatar: View {
    let photo: NSImage?
    let name: String
    let group: Bool
    let size: CGFloat

    var body: some View {
        Group {
            if let photo {
                Image(nsImage: photo).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.55), Color(white: 0.35)], startPoint: .top, endPoint: .bottom)
                    if let initials, !group {
                        Text(initials).font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    } else {
                        Image(systemName: group ? "person.2.fill" : "person.fill").font(.system(size: size * 0.45))
                    }
                }
                .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }

    /// "Sara Ali" → "SA". Nil for a bare phone number or email (no contact found).
    private var initials: String? {
        guard name.first?.isLetter == true, !name.contains("@") else { return nil }
        return String(name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
    }
}

