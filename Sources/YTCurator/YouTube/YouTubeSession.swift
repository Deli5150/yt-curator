import AppKit
import Foundation
import WebKit

/// YouTube sign-in via the real Google login page in a WKWebView, persisted in a dedicated
/// website data store. The resulting cookies are reused for InnerTube requests.
@MainActor
final class YouTubeSession: NSObject {
    static let shared = YouTubeSession()

    /// Fixed identifier so the persistent store (and the sign-in) survives relaunches.
    private static let storeID = UUID(uuidString: "6C1B7E52-3F0A-4C55-9D7B-2B7C0F1A9E11")!

    /// Safari-like UA reduces Google's "browser may not be secure" blocks in WKWebView.
    nonisolated static let safariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15"

    private static let authCookieNames: Set<String> = [
        "SAPISID", "__Secure-1PSID", "__Secure-3PSID", "SID", "SSID", "HSID", "APISID",
    ]
    /// The youtube.com cookies InnerTube actually authenticates with. Google gives these a 7-day
    /// lifetime (the .google.com ones last ~13 months) and a browser renews them as it browses
    /// youtube.com. We only talk to YouTube through URLSession, which drops Set-Cookie, so the app
    /// has to renew them itself (`refreshSession`) or requests go out signed out a week after
    /// sign-in. LOGIN_INFO is deliberately absent: it outlives the session by a year.
    private static let sessionCookieNames: Set<String> = ["SID", "__Secure-1PSID", "__Secure-3PSID"]
    private static let apisidCookieNames: Set<String> = ["SAPISID", "__Secure-3PAPISID"]
    /// Renew once the youtube.com session has less than this left.
    private static let refreshMargin: TimeInterval = 2 * 24 * 3600

    private static let loginURL = URL(string:
        "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2F&hl=en")!

    let dataStore = WKWebsiteDataStore(forIdentifier: YouTubeSession.storeID)

    private var loginWindow: NSWindow?
    private var loginWebView: WKWebView?
    private var loginContinuations: [CheckedContinuation<Bool, Never>] = []
    private var pollTimer: Timer?
    private var finishing = false
    /// Runs in the still-open window once YouTube is signed in (the Google Sync consent).
    private var afterSignIn: (@MainActor () async -> Void)?
    /// A pending OAuth consent: navigations starting with `prefix` end it.
    private var authFlow: (prefix: String, continuation: CheckedContinuation<URL?, Never>)?
    /// The consent opened its own window (no sign-in in progress) and closes it when done.
    private var authOwnsWindow = false

    // MARK: - Cookies

    private func youtubeCookies() async -> [HTTPCookie] {
        let all = await dataStore.httpCookieStore.allCookies()
        return all.filter { $0.domain.hasSuffix("youtube.com") || $0.domain.hasSuffix("google.com") }
    }

    private func youtubeSessionCookies() async -> [HTTPCookie] {
        let now = Date()
        return await youtubeCookies().filter {
            $0.domain.hasSuffix("youtube.com") && !$0.value.isEmpty && ($0.expiresDate.map { $0 > now } ?? true)
        }
    }

    /// Signed in for InnerTube purposes: a live session on youtube.com itself. Google's cookies
    /// alone aren't enough — they only reach youtube.com after the SetSID redirect.
    private func hasAuthCookies() async -> Bool {
        let names = Set(await youtubeSessionCookies().map(\.name))
        return !names.isDisjoint(with: Self.sessionCookieNames) && !names.isDisjoint(with: Self.apisidCookieNames)
    }

    /// When the youtube.com session cookies expire (the earliest of them), or nil if there are none.
    private func youtubeSessionExpiry() async -> Date? {
        await youtubeSessionCookies()
            .filter { Self.sessionCookieNames.contains($0.name) || Self.apisidCookieNames.contains($0.name) }
            .compactMap(\.expiresDate)
            .min()
    }

    private func hasGoogleAuthCookies() async -> Bool {
        let now = Date()
        return await youtubeCookies().contains {
            $0.domain.hasSuffix("google.com") && Self.authCookieNames.contains($0.name) && !$0.value.isEmpty
                && ($0.expiresDate.map { $0 > now } ?? true)
        }
    }

    private var repairWebView: WKWebView?
    private var refreshTask: Task<Bool, Never>?
    private var lastForcedRefresh = Date.distantPast

    /// Renew the youtube.com session from the long-lived Google session by replaying the passive
    /// sign-in in a hidden web view: a signed-in Google account passes straight through SetSID to
    /// youtube.com without any UI. Without `force`, only runs when the session is missing or
    /// within `refreshMargin` of expiring. Concurrent callers share one attempt.
    @discardableResult
    func refreshSession(force: Bool = false) async -> Bool {
        if let refreshTask { return await refreshTask.value }
        let task = Task { () -> Bool in
            let expiry = await self.youtubeSessionExpiry()
            if !force, let expiry, expiry.timeIntervalSinceNow > Self.refreshMargin, await self.hasAuthCookies() {
                return true
            }
            return await self.replayPassiveSignIn(previousExpiry: expiry)
        }
        refreshTask = task
        let ok = await task.value
        refreshTask = nil
        return ok
    }

    /// Forced renewal triggered by a signed-out response, rate-limited so a genuinely signed-out
    /// account can't make every request spin up a web view.
    func refreshAfterSignedOutResponse() async -> Bool {
        if refreshTask == nil {
            guard Date().timeIntervalSince(lastForcedRefresh) > 60 else { return false }
            lastForcedRefresh = Date()
        }
        return await refreshSession(force: true)
    }

    private func replayPassiveSignIn(previousExpiry: Date?) async -> Bool {
        guard await hasGoogleAuthCookies() else {
            Diagnostics.write("session: no Google session to renew youtube.com cookies from")
            return false
        }
        let left = previousExpiry.map { String(format: "%.1fh left", $0.timeIntervalSinceNow / 3600) } ?? "missing"
        Diagnostics.write("session: renewing youtube.com cookies (\(left)) via passive sign-in")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        webView.customUserAgent = Self.safariUserAgent
        repairWebView = webView
        defer {
            webView.stopLoading()
            repairWebView = nil
        }
        webView.load(URLRequest(url: Self.loginURL))
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            guard await hasAuthCookies(), let expiry = await youtubeSessionExpiry() else { continue }
            // Renewed = present now if it was missing, or a later expiry than before.
            if previousExpiry == nil || expiry > previousExpiry!.addingTimeInterval(60) {
                // Let the rest of the youtube.com cookie jar settle.
                try? await Task.sleep(for: .milliseconds(800))
                Diagnostics.write("session: youtube.com cookies renewed, valid until \(expiry.formatted(.iso8601))")
                return true
            }
        }
        Diagnostics.write("session: passive sign-in did not renew youtube.com cookies")
        return false
    }

    /// Cookie header for InnerTube; `.youtube.com` wins over `.google.com` on name collisions.
    func cookieHeader() async -> String {
        let cookies = await youtubeCookies()
        var byName: [String: String] = [:]
        var order: [String] = []
        let google = cookies.filter { !$0.domain.hasSuffix("youtube.com") }
        let youtube = cookies.filter { $0.domain.hasSuffix("youtube.com") }
        for c in google + youtube where !c.value.isEmpty {
            if byName[c.name] == nil { order.append(c.name) }
            byName[c.name] = c.value
        }
        return order.map { "\($0)=\(byName[$0]!)" }.joined(separator: "; ")
    }

    /// Signed in, renewing the youtube.com session first when it's missing or about to expire.
    func isLoggedIn() async -> Bool {
        if await refreshSession() { return true }
        // Renewal failed but an unexpired session may still be usable.
        return await hasAuthCookies()
    }

    /// Cookie names grouped by domain (never values), for the diagnostics log.
    func cookieSummary() async -> String {
        let grouped = Dictionary(grouping: await youtubeCookies(), by: \.domain)
        return grouped.keys.sorted().map { "\($0): \(grouped[$0]!.map(\.name).sorted().joined(separator: ","))" }
            .joined(separator: "\n")
    }

    func logout() async {
        let records = await dataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records)
    }

    // MARK: - Login window

    /// Opens the Google sign-in window. Resolves true once auth cookies appear,
    /// false if the user closes the window without signing in. `afterSignIn` runs in the
    /// still-open window before it closes (Google Sync's consent screen).
    func openLogin(afterSignIn: (@MainActor () async -> Void)? = nil) async -> Bool {
        if let window = loginWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return await withCheckedContinuation { loginContinuations.append($0) }
        }

        let webView = makeLoginWindow(title: "Sign in to YouTube")
        finishing = false
        self.afterSignIn = afterSignIn

        dataStore.httpCookieStore.add(self)
        // Cookie change events can lag — poll as well.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkCookies() }
        }

        webView.load(URLRequest(url: Self.loginURL))
        loginWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()

        return await withCheckedContinuation { loginContinuations.append($0) }
    }

    private func makeLoginWindow(title: String) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 780), configuration: config)
        webView.customUserAgent = Self.safariUserAgent
        webView.navigationDelegate = self

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 780),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.contentMinSize = NSSize(width: 420, height: 560)
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        loginWindow = window
        loginWebView = webView
        return webView
    }

    private func checkCookies() async {
        guard loginWindow != nil, !finishing, await hasAuthCookies() else { return }
        finishing = true
        // Small delay so YouTube can finish setting the full cookie jar.
        try? await Task.sleep(for: .milliseconds(800))
        if let step = afterSignIn {
            afterSignIn = nil
            await step()
        }
        finish(true)
    }

    private func finish(_ loggedIn: Bool) {
        pollTimer?.invalidate()
        pollTimer = nil
        dataStore.httpCookieStore.remove(self)
        afterSignIn = nil
        closeLoginWindow()
        let waiting = loginContinuations
        loginContinuations = []
        waiting.forEach { $0.resume(returning: loggedIn) }
    }

    private func closeLoginWindow() {
        let window = loginWindow
        loginWindow = nil
        loginWebView?.navigationDelegate = nil
        loginWebView = nil
        window?.delegate = nil
        window?.close()
    }

    // MARK: - OAuth consent

    /// Shows an OAuth consent page with this session's Google cookies (so the account is
    /// already signed in), reusing the sign-in window when it's open. Resolves with the redirect
    /// URL once a navigation starts with `redirectPrefix` (never actually loaded), or nil if the
    /// window is closed first.
    func presentAuthorization(url: URL, redirectPrefix: String, title: String) async -> URL? {
        if let pending = authFlow {
            authFlow = nil
            pending.continuation.resume(returning: nil)
        }
        let webView: WKWebView
        if let existing = loginWebView, loginWindow != nil {
            webView = existing
            authOwnsWindow = false
        } else {
            webView = makeLoginWindow(title: title)
            authOwnsWindow = true
        }
        loginWindow?.title = title
        webView.load(URLRequest(url: url))
        loginWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()

        let result = await withCheckedContinuation { authFlow = (redirectPrefix, $0) }
        if authOwnsWindow {
            authOwnsWindow = false
            closeLoginWindow()
        }
        return result
    }

    /// Ends the pending consent if `url` is its redirect. Returns whether it was.
    private func completeAuthFlow(_ url: URL) -> Bool {
        guard let flow = authFlow, url.absoluteString.hasPrefix(flow.prefix) else { return false }
        authFlow = nil
        flow.continuation.resume(returning: url)
        return true
    }
}

extension YouTubeSession: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url, completeAuthFlow(url) { return .cancel }
        return .allow
    }

    /// Backstop for a redirect that slipped past the policy check: loading the loopback URL
    /// fails (nothing listens there), and the error carries the URL.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if let url = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL { _ = completeAuthFlow(url) }
    }
}

extension YouTubeSession: WKHTTPCookieStoreObserver {
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.checkCookies() }
    }
}

extension YouTubeSession: NSWindowDelegate {
    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor in
            guard self.loginWindow != nil else { return }
            // Closing during a consent step cancels the consent.
            if let flow = self.authFlow {
                self.authFlow = nil
                flow.continuation.resume(returning: nil)
            }
            if self.authOwnsWindow {
                self.authOwnsWindow = false
                self.closeLoginWindow()
                return
            }
            // Dismissed without completing login — check cookies one last time.
            let ok = await self.isLoggedIn()
            self.finish(ok)
        }
    }
}
