import AppKit
import CryptoKit
import Security

// Spotify Web API: only used for the song list. Playback controls still go through AppleScript.
// Sign-in is OAuth with PKCE, so the app holds no client secret; the refresh token lives in the Keychain.

struct Song: Identifiable, Equatable {
    let id: String      // spotify:track:… URI
    let name: String
    let artist: String
    let art: URL?
}

@MainActor
final class WebAPI: ObservableObject {
    @Published var signedIn = Keychain.refreshToken != nil
    @Published var songs: [Song] = []
    @Published var listTitle = "Up Next"
    @Published var contextURI: String?   // playlist/album the list came from; nil = queue
    @Published var error: String?
    @Published var scopes: String?   // what the sign-in allows; nil until the first token
    /// Signed in before playback control was added: reconnect once so playing never shows Spotify's window.
    var needsReconnect: Bool { signedIn && scopes.map { !$0.contains("user-modify-playback-state") } ?? false }
    @Published var playlists: [Song] = []   // your library's playlists (id = playlist URI), shown when Spotify is closed

    static let redirect = "miniplayer://callback"
    let clientID = Bundle.main.object(forInfoDictionaryKey: "SpotifyClientID") as? String ?? ""
    private var verifier = ""
    private var state = ""
    private var accessToken: String?
    private var expiresAt = Date.distantPast

    // MARK: Sign-in

    func signIn() {
        guard !clientID.isEmpty else { error = "Add your Spotify Client ID first."; return }
        verifier = Self.randomURLSafe(64)
        state = Self.randomURLSafe(16)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(string: "https://accounts.spotify.com/authorize")!
        c.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.redirect),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "state", value: state),
            .init(name: "scope", value: "user-read-playback-state user-read-currently-playing user-modify-playback-state playlist-read-private playlist-read-collaborative"),
        ]
        NSWorkspace.shared.open(c.url!)
    }

    /// Called when the browser sends us back to miniplayer://callback?code=…&state=…
    func handleCallback(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        // Reject callbacks we didn't start (CSRF) and denied logins.
        guard !state.isEmpty, value("state") == state, let code = value("code") else {
            error = value("error").map { "Spotify sign-in failed: \($0)" } ?? "Sign-in didn't match; try again."
            return
        }
        state = ""
        Task {
            do {
                try await token(["grant_type": "authorization_code", "code": code,
                                 "redirect_uri": Self.redirect, "client_id": clientID, "code_verifier": verifier])
                signedIn = true
                error = nil
                await loadList()
            } catch { self.error = "Sign-in failed: \(error.localizedDescription)" }
        }
    }

    func signOut() {
        Keychain.refreshToken = nil
        accessToken = nil
        signedIn = false
        songs = []
    }

    private func token(_ form: [String: String]) async throws {
        var req = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var c = URLComponents()
        c.queryItems = form.map { .init(name: $0.key, value: $0.value) }
        req.httpBody = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let access = json["access_token"] as? String else {
            if json["error"] as? String == "invalid_grant" { signOut() } // refresh token revoked or expired
            throw APIError(json["error_description"] as? String ?? "token request failed")
        }
        accessToken = access
        expiresAt = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
        if let refresh = json["refresh_token"] as? String { Keychain.refreshToken = refresh }
        if let sc = json["scope"] as? String { scopes = sc }
    }

    private func ensureToken() async throws {
        if accessToken == nil || Date() > expiresAt {
            guard let refresh = Keychain.refreshToken else { signedIn = false; throw APIError("not signed in") }
            try await token(["grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientID])
        }
    }

    // MARK: Playback (Spotify Connect)

    /// Starts playback on this Mac's Spotify without AppleScript, so its window never comes forward.
    /// A playlist/album `context` (optionally from `track`), or a single `track`. Returns false if it couldn't
    /// (not reconnected yet, no Premium, Spotify not ready); callers then fall back to AppleScript.
    func play(context: String?, track: String? = nil) async -> Bool {
        guard signedIn else { return false }
        do {
            try await ensureToken()
            guard !needsReconnect else { return false }
            let devices = try await get("/me/player/devices")["devices"] as? [[String: Any]] ?? []
            let computers = devices.filter { $0["type"] as? String == "Computer" }
            guard let id = (computers.first { $0["is_active"] as? Bool == true } ?? computers.first)?["id"] as? String
            else { return false }
            var body: [String: Any] = [:]
            if let context {
                body["context_uri"] = context
                if let track { body["offset"] = ["uri": track] }
            } else if let track {
                body["uris"] = [track]
            }
            var req = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/play?device_id=\(id)")!)
            req.httpMethod = "PUT"
            req.setValue("Bearer \(accessToken!)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            return false
        }
    }

    private func get(_ path: String) async throws -> [String: Any] {
        try await ensureToken()
        var req = URLRequest(url: URL(string: "https://api.spotify.com/v1" + path)!)
        req.setValue("Bearer \(accessToken!)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 204 { return [:] }  // nothing playing
        guard status == 200 else { throw APIError("Spotify returned \(status) for \(path)") }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    // MARK: Song list

    /// The playlist or album you're playing from; falls back to your queue when there's no context.
    func loadList() async {
        guard signedIn else { return }
        do {
            let player = try await get("/me/player")
            let context = player["context"] as? [String: Any]
            let uri = context?["uri"] as? String ?? ""
            let parts = uri.split(separator: ":")
            if parts.count == 3, parts[1] == "playlist" {
                let id = parts[2]
                do {
                    let meta = try await get("/playlists/\(id)?fields=name")
                    let page = try await get("/playlists/\(id)/tracks?limit=100&fields=items(track(uri,name,artists(name),album(images)))")
                    let rows = page["items"] as? [[String: Any]] ?? []
                    apply(rows.compactMap { Self.song($0["track"] as? [String: Any]) }, title: meta["name"] as? String ?? "Playlist", context: uri)
                    error = nil
                    return
                } catch {
                    // Spotify-made playlists (Daily Mix, Radio, Discover Weekly…) return 403 to new apps; show the queue instead.
                }
            } else if parts.count == 3, parts[1] == "album" {
                let album = try await get("/albums/\(parts[2])")
                let art = Self.smallestImage(album["images"])
                let rows = (album["tracks"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
                apply(rows.compactMap { Self.song($0, art: art) }, title: album["name"] as? String ?? "Album", context: uri)
                error = nil
                return
            }
            let q = try await get("/me/player/queue")
            // Keep the playlist as context so picking a queued song carries on through that playlist.
            apply((q["queue"] as? [[String: Any]] ?? []).compactMap { Self.song($0) }, title: "Up Next", context: uri.isEmpty ? nil : uri)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadPlaylists() async {
        guard signedIn else { return }
        do {
            let page = try await get("/me/playlists?limit=50")
            playlists = (page["items"] as? [[String: Any]] ?? []).compactMap { p in
                guard let uri = p["uri"] as? String, let name = p["name"] as? String else { return nil }
                let count = ((p["tracks"] ?? p["items"]) as? [String: Any])?["total"] as? Int
                let owner = (p["owner"] as? [String: Any])?["display_name"] as? String ?? ""
                return Song(id: uri, name: name, artist: count.map { "\($0) songs" } ?? owner, art: Self.smallestImage(p["images"]))
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ s: [Song], title: String, context: String?) {
        songs = s
        listTitle = title
        contextURI = context
    }

    private static func song(_ t: [String: Any]?, art: URL? = nil) -> Song? {
        guard let t, let uri = t["uri"] as? String, uri.hasPrefix("spotify:track:"), let name = t["name"] as? String else { return nil }
        let artist = (t["artists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }.joined(separator: ", ") ?? ""
        return Song(id: uri, name: name, artist: artist,
                    art: art ?? smallestImage((t["album"] as? [String: Any])?["images"]))
    }

    private static func smallestImage(_ images: Any?) -> URL? {
        ((images as? [[String: Any]])?.last?["url"] as? String).flatMap(URL.init(string:))
    }

    // MARK: Helpers

    private static func randomURLSafe(_ bytes: Int) -> String {
        base64URL(Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }))
    }

    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

struct APIError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

enum Keychain {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                               kSecAttrService as String: "local.spotify-mini-player",
                                               kSecAttrAccount as String: "refresh-token"]
    static var refreshToken: String? {
        get {
            var q = base
            q[kSecReturnData as String] = true
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
        set {
            SecItemDelete(base as CFDictionary)
            guard let newValue else { return }
            var q = base
            q[kSecValueData as String] = Data(newValue.utf8)
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}
