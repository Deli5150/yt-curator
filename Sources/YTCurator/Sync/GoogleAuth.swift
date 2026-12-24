import CryptoKit
import Foundation

/// The Google Sync exception to the app's no-OAuth rule: Drive's appDataFolder is only reachable
/// with an OAuth token. Consent runs in the YouTube sign-in window (same WebKit data store, so the
/// account is already signed in) and only asks for the hidden per-app Drive folder.
struct GoogleOAuthConfig: Sendable {
    var clientId: String
    var clientSecret: String

    static let fileName = "google-oauth.json"

    /// A Desktop-app OAuth client: bundled into release builds by `scripts/bundle.sh` from
    /// `Config/google-oauth.json`, or dropped into Application Support for `swift run` builds.
    /// Accepts the client JSON exactly as the Google Cloud console downloads it.
    static func load() -> GoogleOAuthConfig? {
        let candidates = [
            Bundle.main.url(forResource: "google-oauth", withExtension: "json"),
            AppPaths.supportDir.appending(path: fileName),
        ]
        for url in candidates.compactMap({ $0 }) {
            guard let data = try? Data(contentsOf: url),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let body = root["installed"] as? [String: Any] ?? root
            let id = body["client_id"] as? String ?? body["clientId"] as? String
            let secret = body["client_secret"] as? String ?? body["clientSecret"] as? String
            if let id, let secret, !id.isEmpty, !secret.isEmpty {
                return GoogleOAuthConfig(clientId: id, clientSecret: secret)
            }
        }
        return nil
    }
}

struct SyncError: LocalizedError, Sendable {
    enum Kind: Sendable { case notConfigured, notConnected, cancelled, reauthRequired, http, newerSchema, other }
    var kind: Kind
    var message: String
    var errorDescription: String? { message }

    static let notConnected = SyncError(kind: .notConnected, message: "Google Sync is off.")
    static let cancelled = SyncError(kind: .cancelled, message: "Google Sync was not turned on.")
    static let reauthRequired = SyncError(kind: .reauthRequired,
                                          message: "Google Sync lost access to your account. Reconnect to resume syncing.")
}

/// OAuth tokens for Google Sync. The refresh token lives in a 0600 file next to app-data.json
/// rather than the Keychain: the app is ad-hoc signed, so every update would re-prompt for
/// Keychain access (the YouTube cookies sit in a plain WebKit store on disk too).
actor GoogleAuth {
    static let shared = GoogleAuth()

    static let driveScope = "https://www.googleapis.com/auth/drive.appdata"
    static let scopes = "openid email \(driveScope)"
    /// Loopback redirect for Desktop clients. Nothing listens on it: the sign-in web view
    /// catches the navigation before it leaves the app.
    static let redirectURI = "http://127.0.0.1:47823/oauth2callback"

    private struct Stored: Codable {
        var refreshToken: String
        var email: String?
    }

    private let fileURL: URL
    private let session = URLSession(configuration: .ephemeral)
    private var stored: Stored?
    private var accessToken: String?
    private var accessTokenExpiry = Date.distantPast
    private var refreshTask: Task<String, Error>?

    init(directory: URL = AppPaths.supportDir.appending(path: "sync", directoryHint: .isDirectory)) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appending(path: "google-token.json")
        stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
    }

    var isConnected: Bool { stored != nil }
    var email: String? { stored?.email }

    // MARK: - Authorization

    /// Runs the consent screen in the Google sign-in window and stores the refresh token.
    /// Returns the account's email.
    @discardableResult
    func authorize() async throws -> String? {
        guard let config = GoogleOAuthConfig.load() else {
            throw SyncError(kind: .notConfigured, message: "Google Sync isn't set up in this build.")
        }
        let verifier = Self.randomURLSafe(32)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(16)

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "client_id", value: config.clientId),
            .init(name: "redirect_uri", value: Self.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scopes),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            // Always issue a refresh token, even when the app was authorized before.
            .init(name: "prompt", value: "consent"),
        ]
        guard let callback = await YouTubeSession.shared.presentAuthorization(
            url: components.url!, redirectPrefix: Self.redirectURI, title: "Turn On Google Sync"
        ) else { throw SyncError.cancelled }

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = param("error") {
            Diagnostics.write("sync: authorization returned \(error)")
            throw error == "access_denied" ? SyncError.cancelled : SyncError(kind: .other, message: "Google sign-in failed (\(error)).")
        }
        guard param("state") == state, let code = param("code") else {
            throw SyncError(kind: .other, message: "Google sign-in returned an unexpected response.")
        }

        let json = try await tokenRequest([
            "code": code,
            "client_id": config.clientId,
            "client_secret": config.clientSecret,
            "redirect_uri": Self.redirectURI,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
        // Google's consent screen lets the user untick individual scopes.
        guard (json["scope"] as? String ?? "").contains(Self.driveScope) else {
            throw SyncError(kind: .other, message: "Google Sync needs access to its app data in Google Drive. Try again and leave that box checked.")
        }
        guard let refresh = json["refresh_token"] as? String, let access = json["access_token"] as? String else {
            throw SyncError(kind: .other, message: "Google didn't return a sign-in token.")
        }
        let email = (json["id_token"] as? String).flatMap(Self.emailFromIDToken)
        stored = Stored(refreshToken: refresh, email: email)
        persist()
        accessToken = access
        accessTokenExpiry = Date().addingTimeInterval((json["expires_in"] as? Double ?? 3600) - 60)
        Diagnostics.write("sync: authorized Google Sync")
        return email
    }

    /// Forget the tokens and revoke the grant (best effort).
    func disconnect() async {
        let token = stored?.refreshToken
        stored = nil
        accessToken = nil
        refreshTask?.cancel()
        refreshTask = nil
        try? FileManager.default.removeItem(at: fileURL)
        guard let token else { return }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(["token": token])
        _ = try? await session.data(for: request)
    }

    // MARK: - Authorized requests

    /// Sends a Google API request with a bearer token, refreshing it once on a 401.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            var authorized = request
            authorized.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: authorized)
            } catch {
                throw SyncError(kind: .http, message: "Couldn't reach Google: \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else { throw SyncError(kind: .http, message: "No response from Google.") }
            if http.statusCode == 401, attempt == 0 {
                attempt += 1
                accessToken = nil
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                let detail = Self.errorMessage(data) ?? "status \(http.statusCode)"
                throw SyncError(kind: .http, message: "Google Drive request failed: \(detail)")
            }
            return (data, http)
        }
    }

    private func validAccessToken() async throws -> String {
        if let accessToken, accessTokenExpiry > Date() { return accessToken }
        if let refreshTask { return try await refreshTask.value }
        guard let refresh = stored?.refreshToken, let config = GoogleOAuthConfig.load() else { throw SyncError.notConnected }
        let task = Task { () throws -> String in
            let json = try await self.tokenRequest([
                "refresh_token": refresh,
                "client_id": config.clientId,
                "client_secret": config.clientSecret,
                "grant_type": "refresh_token",
            ])
            guard let access = json["access_token"] as? String else {
                throw SyncError(kind: .other, message: "Google didn't return an access token.")
            }
            self.storeAccessToken(access, expiresIn: json["expires_in"] as? Double ?? 3600)
            return access
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func storeAccessToken(_ token: String, expiresIn: Double) {
        accessToken = token
        accessTokenExpiry = Date().addingTimeInterval(expiresIn - 60)
    }

    private func tokenRequest(_ form: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formEncode(form)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw SyncError(kind: .http, message: "Couldn't reach Google: \(error.localizedDescription)")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let code = json["error"] as? String ?? "status \(status)"
            Diagnostics.write("sync: token request failed: \(code)")
            if code == "invalid_grant" {
                // Revoked, expired, or the password changed: the stored grant is dead.
                stored = nil
                accessToken = nil
                try? FileManager.default.removeItem(at: fileURL)
                throw SyncError.reauthRequired
            }
            throw SyncError(kind: .http, message: "Google sign-in failed (\(code)).")
        }
        return json
    }

    private func persist() {
        guard let stored, let data = try? JSONEncoder().encode(stored) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            log.error("Could not save Google Sync token: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Helpers

    private static func errorMessage(_ data: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any] { return error["message"] as? String }
        return json["error_description"] as? String ?? json["error"] as? String
    }

    /// The id_token comes straight from Google's token endpoint over TLS, so reading its
    /// payload without verifying the signature is fine for a display-only email.
    static func emailFromIDToken(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return json["email"] as? String
    }

    static func formEncode(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&").utf8)
    }

    static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return base64URL(data)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The one sync file in Drive's hidden appDataFolder (Drive API v3).
enum DriveAppData {
    static let fileName = "ytcurator-sync.json"

    struct File: Decodable, Sendable {
        var id: String
        /// Bumped by Drive on every change: detects a write from another Mac between our
        /// read and write.
        var version: String?
    }

    private static let fields = "id,version"

    /// The oldest file of that name, so two Macs that raced to create it converge on one.
    static func find() async throws -> File? {
        var c = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        c.queryItems = [
            .init(name: "spaces", value: "appDataFolder"),
            .init(name: "q", value: "name = '\(fileName)' and trashed = false"),
            .init(name: "orderBy", value: "createdTime"),
            .init(name: "fields", value: "files(\(fields))"),
        ]
        struct List: Decodable { var files: [File] }
        let (data, _) = try await GoogleAuth.shared.send(request(c.url!))
        return try JSONDecoder().decode(List.self, from: data).files.first
    }

    static func metadata(_ id: String) async throws -> File {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?fields=\(fields)")!
        let (data, _) = try await GoogleAuth.shared.send(request(url))
        return try JSONDecoder().decode(File.self, from: data)
    }

    static func download(_ id: String) async throws -> Data {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!
        return try await GoogleAuth.shared.send(request(url)).0
    }

    static func create(_ body: Data) async throws -> File {
        let boundary = "ytcurator-\(UUID().uuidString)"
        let metadata = #"{"name":"\#(fileName)","parents":["appDataFolder"]}"#
        var multipart = Data()
        multipart.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n\(metadata)\r\n".utf8))
        multipart.append(Data("--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8))
        multipart.append(body)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var r = request(URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=\(fields)")!)
        r.httpMethod = "POST"
        r.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        r.httpBody = multipart
        let (data, _) = try await GoogleAuth.shared.send(r)
        return try JSONDecoder().decode(File.self, from: data)
    }

    static func update(_ id: String, _ body: Data) async throws -> File {
        var r = request(URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(id)?uploadType=media&fields=\(fields)")!)
        r.httpMethod = "PATCH"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = body
        let (data, _) = try await GoogleAuth.shared.send(r)
        return try JSONDecoder().decode(File.self, from: data)
    }

    private static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 20
        return r
    }
}
