import AppKit
import WebKit

// MARK: - Gemini (gemini.google.com usage page) — 実験的, off by default

/// The user signs in to Google once in a small window. The sign-in lives only in Denko's own
/// web store; Denko never reads, copies or sends its cookies. To read the usage, a hidden page
/// opens gemini.google.com/usage with that store and takes the two meters' text, the same
/// numbers the user sees there.
@MainActor
enum GeminiWeb {
    private static let storeID = UUID(uuidString: "6B1F3C2E-6A3D-4C55-9E1A-3F0B5D7C9A21")!
    static let store = WKWebsiteDataStore(forIdentifier: storeID)
    /// Google's sign-in expects a regular browser.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static let signedInKey = "geminiWebSignedIn"
    static var isSignedIn: Bool {
        get { UserDefaults.standard.bool(forKey: signedInKey) }
        set { UserDefaults.standard.set(newValue, forKey: signedInKey) }
    }

    static func signOut() async {
        isSignedIn = false
        GeminiWebUsage.clearCache()
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    static func configuration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        // The reader's page is never on screen; keep its timers running anyway.
        config.preferences.inactiveSchedulingPolicy = .none
        return config
    }
}

/// The one-time sign-in window. It closes itself once gemini.google.com opens signed in.
@MainActor
final class GeminiWebLogin: NSObject, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    static let shared = GeminiWebLogin()

    private var window: NSWindow?
    private var web: WKWebView?
    private var onSignedIn: (() -> Void)?

    func start(onSignedIn: @escaping () -> Void) {
        self.onSignedIn = onSignedIn
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: GeminiWeb.configuration())
        web.customUserAgent = GeminiWeb.userAgent
        web.navigationDelegate = self
        web.uiDelegate = self
        self.web = web
        let next = "https://gemini.google.com/app"
        web.load(URLRequest(url: URL(string: "https://accounts.google.com/ServiceLogin?continue=\(next.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? next)")!))

        let w = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = String(localized: "Google にログイン")
        w.contentView = web
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        w.makeKeyAndOrderFront(nil)
        MainMenu.updateActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in await self.check() }
    }

    /// Gemini puts its request token on the page only for a signed-in account. Checked on
    /// every load and once a second, since the sign-in can end in a page-script redirect.
    private func check() async {
        guard let web, web.url?.host == "gemini.google.com" else { return }
        let token = try? await web.evaluateJavaScript("(window.WIZ_global_data && WIZ_global_data.SNlM0e) || ''") as? String
        if let token, !token.isEmpty { finish() }
    }

    private var poll: Timer?

    /// Pop-ups from the sign-in open in the same window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    private func finish() {
        guard window != nil else { return }
        GeminiWeb.isSignedIn = true
        GeminiWebUsage.clearCache()
        let done = onSignedIn
        onSignedIn = nil
        window?.close()
        done?()
    }

    func windowWillClose(_ notification: Notification) {
        poll?.invalidate()
        poll = nil
        web?.navigationDelegate = nil
        web = nil
        window = nil
        DispatchQueue.main.async { MainMenu.updateActivationPolicy() }
    }
}

enum GeminiWebUsage {
    /// The usage page is heavy, so it's opened at most this often.
    private static let minInterval: TimeInterval = 5 * 60
    @MainActor private static var cached: AIUsage?
    @MainActor private static var reading: Task<AIUsage, Error>?

    @MainActor static func clearCache() { cached = nil }

    @MainActor
    static func fetch() async throws -> AIUsage {
        guard GeminiWeb.isSignedIn else {
            throw AIUsageError(message: String(localized: "gemini.google.com にログインしていません。設定の「実験的」からログインしてください。"))
        }
        if let cached, Date().timeIntervalSince(cached.updatedAt) < minInterval { return cached }
        if let reading { return try await reading.value }
        let task = Task { @MainActor in
            let text = try await GeminiUsagePage().read()
            return try parse(text, now: Date())
        }
        reading = task
        defer { reading = nil }
        let usage = try await task.value
        cached = usage
        return usage
    }

    /// Reads the page text, e.g. "現在の使用量 info 20% 使用中 20:28にリセット 1 週間の上限
    /// 11月10日の19:28にリセットされます 14% 使用中". The page is always opened in Japanese.
    static func parse(_ text: String, now: Date) throws -> AIUsage {
        let t = text.replacingOccurrences(of: "\u{00A0}", with: " ")
        let split = t.range(of: "週間")
        let shortPart = split.map { String(t[..<$0.lowerBound]) } ?? t
        let weekPart = split.map { String(t[$0.upperBound...]) } ?? ""

        func percent(_ s: String) -> Double? {
            first(#"(\d{1,3}(?:\.\d+)?)\s*%\s*使用"#, in: s).flatMap { Double($0[0]) }
        }
        let cal = Calendar.current
        func shortReset(_ s: String) -> Date? {
            guard let m = first(#"(\d{1,2}):(\d{2})\s*に\s*リセット"#, in: s),
                  let h = Int(m[0]), let min = Int(m[1]),
                  var d = cal.date(bySettingHour: h, minute: min, second: 0, of: now) else { return nil }
            if d <= now { d = cal.date(byAdding: .day, value: 1, to: d) ?? d }
            return d
        }
        func weekReset(_ s: String) -> Date? {
            guard let m = first(#"(\d{1,2})月(\d{1,2})日\D{0,3}(\d{1,2}):(\d{2})"#, in: s),
                  let mo = Int(m[0]), let day = Int(m[1]), let h = Int(m[2]), let min = Int(m[3]) else { return nil }
            var c = cal.dateComponents([.year], from: now)
            c.month = mo; c.day = day; c.hour = h; c.minute = min
            guard var d = cal.date(from: c) else { return nil }
            if d < now.addingTimeInterval(-86_400) { d = cal.date(byAdding: .year, value: 1, to: d) ?? d }
            return d
        }

        let short = percent(shortPart)
        let week = percent(weekPart)
        guard short != nil || week != nil else {
            throw AIUsageError(message: String(localized: "Gemini の使用状況ページを読み取れませんでした。"))
        }
        return AIUsage(
            primary: AIWindow(label: String(localized: "5時間枠"), percent: short ?? 0,
                              resetsAt: shortReset(shortPart), windowMinutes: 300),
            secondary: week.map { AIWindow(label: String(localized: "週間"), percent: $0,
                                           resetsAt: weekReset(weekPart), windowMinutes: 10_080) },
            updatedAt: now, source: "gemini.google.com")
    }

    private static func first(_ pattern: String, in s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
    }
}

/// One hidden visit to gemini.google.com/usage. Returns the page text once the meters show.
@MainActor
private final class GeminiUsagePage: NSObject {
    private var web: WKWebView?

    func read() async throws -> String {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 900), configuration: GeminiWeb.configuration())
        web.customUserAgent = GeminiWeb.userAgent
        self.web = web
        defer { web.stopLoading(); self.web = nil }
        web.load(URLRequest(url: URL(string: "https://gemini.google.com/usage?hl=ja")!))

        let script = """
        JSON.stringify({host: location.host, path: location.pathname,
          signed: !!(window.WIZ_global_data && WIZ_global_data.SNlM0e),
          text: (document.querySelector('main') || document.body || {}).innerText || ''})
        """
        struct State: Decodable { let host: String; let path: String; let signed: Bool; let text: String }
        for _ in 0..<30 {
            try await Task.sleep(for: .seconds(1))
            guard !web.isLoading,
                  let json = try? await web.evaluateJavaScript(script) as? String,
                  let s = try? JSONDecoder().decode(State.self, from: Data(json.utf8)) else { continue }
            if s.host == "accounts.google.com" || (s.host == "gemini.google.com" && s.path != "/usage") {
                GeminiWeb.isSignedIn = false
                throw AIUsageError(message: String(localized: "gemini.google.com のログインが切れました。設定の「実験的」からもう一度ログインしてください。"))
            }
            if s.text.range(of: #"\d\s*%\s*使用"#, options: .regularExpression) != nil { return s.text }
        }
        throw AIUsageError(message: String(localized: "Gemini の使用状況ページが開けませんでした。"))
    }
}
