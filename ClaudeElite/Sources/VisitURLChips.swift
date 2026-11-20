import SwiftUI
import AppKit
import WebKit

// MARK: - URL detection
//
// Pulls http(s) URLs out of an assistant message and ranks them. URLs that
// follow a "visit cue" ("Open ", "Visit ", "Go to ", "→ ", a bullet point)
// are surfaced first because they're the ones the assistant is asking the
// user to actually click. Trailing punctuation (`)`, `.`, `,`, `]`, `>`,
// `:`, `;`, `!`, `?`, backtick) is stripped so URL fragments at the end of
// a sentence don't carry the prose's punctuation along.

struct DetectedURL: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let host: String
    /// Display label — uses `developer.apple.com` style for known long
    /// hosts, otherwise just the host. Apple URLs get the rocket because
    /// the user specifically called out apple.com pages.
    let label: String
    /// Whether the URL was preceded by an "open"/"visit"/bullet cue.
    let cued: Bool
    /// Whether this is a known apple.com or developer.apple.com URL —
    /// these get the special "open in Safari/WKWebView" treatment.
    let isAppleHost: Bool
}

enum VisitURLDetector {
    /// Anchored URL pattern. Captures http/https URLs with optional path,
    /// query, fragment. Stops at whitespace, quotes, parens (when balanced),
    /// brackets, backticks.
    private static let urlPattern: String =
        #"https?://[^\s<>"'`\[\]{}]+"#

    /// Cue phrases that indicate the assistant is asking the user to visit
    /// the URL right after. Matched case-insensitively at start of line or
    /// after whitespace.
    private static let cueWords: [String] = [
        "open ", "visit ", "go to ", "navigate to ", "head to ",
        "browse to ", "see ", "check out ", "→ ", "👉 ",
    ]

    static func detect(in text: String) -> [DetectedURL] {
        guard let re = try? NSRegularExpression(pattern: urlPattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = text as NSString
        let matches = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [DetectedURL] = []
        let stripChars = CharacterSet(charactersIn: ",.;:!?\"'`)]}>")

        for m in matches {
            var raw = ns.substring(with: m.range)
            // Walk backward stripping trailing punctuation. Stop after a
            // closing paren only if the URL has no opening paren (so we
            // keep `https://wiki.x/Page_(disambig)` intact).
            while let last = raw.last,
                  CharacterSet(charactersIn: String(last)).isSubset(of: stripChars) {
                if last == ")" && raw.contains("(") { break }
                raw.removeLast()
            }
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty else { continue }

            // Look back up to 24 chars for a cue word.
            let cued: Bool = {
                let start = max(0, m.range.location - 24)
                let window = ns.substring(with: NSRange(location: start, length: m.range.location - start)).lowercased()
                if window.hasSuffix("- ") || window.hasSuffix("* ") {
                    return true
                }
                return Self.cueWords.contains(where: { window.hasSuffix($0) })
            }()

            if seen.contains(raw) { continue }
            seen.insert(raw)

            let isApple = host.hasSuffix("apple.com")
            out.append(DetectedURL(
                url: url,
                host: host,
                label: prettyLabel(for: url),
                cued: cued,
                isAppleHost: isApple
            ))
        }
        // Cued URLs first, then by appearance order. Cap at 5 chips so a
        // link-heavy message doesn't carpet-bomb the bubble.
        let sorted = out.enumerated().sorted { a, b in
            if a.element.cued != b.element.cued { return a.element.cued }
            return a.offset < b.offset
        }
        return Array(sorted.prefix(5).map(\.element))
    }

    private static func prettyLabel(for url: URL) -> String {
        let host = url.host ?? url.absoluteString
        // For apple.com URLs, surface the leaf path segment if it adds info.
        let path = url.path
        if host.hasSuffix("apple.com"),
           !path.isEmpty, path != "/" {
            let leaf = path.split(separator: "/").last.map(String.init) ?? ""
            if !leaf.isEmpty, leaf.count <= 24 {
                return "\(host) · \(leaf)"
            }
        }
        return host
    }
}

// MARK: - Chip bar UI
//
// A horizontally-flowing row of "Visit URL" pills that appears below an
// assistant message when the renderer detects URLs. Each chip has a globe
// icon (lazy-replaced by a fetched favicon) + host label + small chevron.
// Clicking pops up MiniBrowserWindow centered on the screen.

struct VisitURLChipBar: View {
    let urls: [DetectedURL]
    @State private var appeared = false

    var body: some View {
        ChipFlow(spacing: 6, lineSpacing: 4) {
            ForEach(urls) { d in
                VisitURLChip(detected: d)
                    .opacity(appeared ? 1 : 0)
                    .offset(y: appeared ? 0 : 6)
            }
        }
        .padding(.top, 4)
        .onAppear {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78).delay(0.05)) {
                appeared = true
            }
        }
    }
}

struct VisitURLChip: View {
    let detected: DetectedURL

    @State private var hovering = false
    @State private var pulse = false
    @State private var favicon: NSImage? = nil

    private var accent: Color {
        detected.isAppleHost
            ? Color(hex: "7CC8FF")
            : Theme.claudeOrange
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.18))
                        .frame(width: 18, height: 18)
                    if let fav = favicon {
                        Image(nsImage: fav)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 12, height: 12)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    } else {
                        Image(systemName: detected.isAppleHost ? "applelogo" : "globe")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(accent)
                    }
                    if pulse {
                        Circle()
                            .stroke(accent.opacity(0.55), lineWidth: 1.5)
                            .frame(width: 22, height: 22)
                            .scaleEffect(pulse ? 1.45 : 1.0)
                            .opacity(pulse ? 0 : 1)
                    }
                }
                Text(detected.cued ? "Visit \(detected.label)" : detected.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(accent)
                    .lineLimit(1)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(accent.opacity(0.75))
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(
                LinearGradient(
                    colors: [accent.opacity(hovering ? 0.20 : 0.10),
                             accent.opacity(hovering ? 0.10 : 0.05)],
                    startPoint: .top, endPoint: .bottom)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(accent.opacity(hovering ? 0.85 : 0.45), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .shadow(color: accent.opacity(hovering ? 0.35 : 0), radius: 6, x: 0, y: 1)
            .scaleEffect(hovering ? 1.04 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { h in
            withAnimation(.easeOut(duration: 0.15)) { hovering = h }
        }
        .help(detected.url.absoluteString)
        .onAppear { loadFavicon() }
        .contextMenu {
            Button("Open in built-in browser") { open() }
            Button("Open in Safari") {
                NSWorkspace.shared.open(detected.url)
            }
            Divider()
            Button("Copy URL") {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(detected.url.absoluteString, forType: .string)
            }
        }
    }

    private func open() {
        // Tap pulse for the click feedback.
        pulse = false
        withAnimation(.easeOut(duration: 0.55)) { pulse = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { pulse = false }
        MiniBrowserWindowController.show(url: detected.url)
    }

    private func loadFavicon() {
        guard favicon == nil,
              let host = detected.url.host,
              let scheme = detected.url.scheme,
              let favURL = URL(string: "\(scheme)://\(host)/favicon.ico") else { return }
        FaviconCache.shared.fetch(favURL) { img in
            favicon = img
        }
    }
}

// MARK: - Favicon cache (shared, lightweight)

@MainActor
final class FaviconCache {
    static let shared = FaviconCache()
    private var cache: [String: NSImage] = [:]
    private var inflight: [String: [(NSImage?) -> Void]] = [:]

    func fetch(_ url: URL, completion: @escaping (NSImage?) -> Void) {
        let key = url.absoluteString
        if let img = cache[key] { completion(img); return }
        if inflight[key] != nil {
            inflight[key]?.append(completion)
            return
        }
        inflight[key] = [completion]
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let img: NSImage? = data.flatMap { NSImage(data: $0) }
            DispatchQueue.main.async {
                if let img = img { self.cache[key] = img }
                let pending = self.inflight.removeValue(forKey: key) ?? []
                for c in pending { c(img) }
            }
        }.resume()
    }
}

// MARK: - Mini browser window
//
// Pops a 1024×720 window with a WKWebView and our own browser chrome:
// red/yellow/green close-window dots, back/forward, reload, address bar,
// "Open in Safari", and an animated progress bar at the top. Re-using a
// single shared controller per launch so cookies and session state stick
// around between visits.

@MainActor
final class MiniBrowserWindowController: NSObject {
    private static var active: [MiniBrowserWindowController] = []

    static func show(url: URL) {
        let c = MiniBrowserWindowController(url: url)
        active.append(c)
        c.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    let window: NSWindow
    let webView: WKWebView
    private var hostingView: NSHostingView<MiniBrowserView>!
    private let state: MiniBrowserState

    init(url: URL) {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore.default()
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        view.allowsBackForwardNavigationGestures = true
        self.webView = view

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isReleasedWhenClosed = false
        win.title = url.host ?? "Browser"
        win.center()
        win.minSize = NSSize(width: 640, height: 420)
        win.backgroundColor = NSColor(Theme.bg)
        self.window = win

        self.state = MiniBrowserState(initialURL: url)
        super.init()
        state.controller = self

        let host = NSHostingView(rootView: MiniBrowserView(state: state, webView: view))
        host.frame = win.contentView!.bounds
        host.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(host)
        self.hostingView = host

        win.delegate = self
        view.navigationDelegate = state
        view.uiDelegate = state
        view.load(URLRequest(url: url))
    }

    func close() {
        window.close()
    }
}

extension MiniBrowserWindowController: NSWindowDelegate {
    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor in
            MiniBrowserWindowController.active.removeAll { $0 === self }
        }
    }
}

@MainActor
final class MiniBrowserState: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    @Published var addressText: String
    @Published var displayedURL: URL
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = true
    @Published var progress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isAppleSignIn: Bool = false
    weak var controller: MiniBrowserWindowController?

    // Keychain accounts for Apple ID auto-fill (stored under the
    // ClaudeElite service via the existing Keychain wrapper).
    private static let appleIdAccount         = "appleId.email"
    private static let appleIdPasswordAccount = "appleId.password"

    private static let appleSignInHosts: Set<String> = [
        "idmsa.apple.com",
        "appleid.apple.com",
    ]

    private func recomputeAppleSignIn(for url: URL?) {
        guard let host = url?.host?.lowercased() else { isAppleSignIn = false; return }
        if Self.appleSignInHosts.contains(host) { isAppleSignIn = true; return }
        // developer.apple.com routes that funnel through the IDMSA frame.
        if host == "developer.apple.com" {
            let path = url?.path.lowercased() ?? ""
            isAppleSignIn = path.contains("/account") || path.contains("/sign-in") || path.contains("/login")
            return
        }
        isAppleSignIn = false
    }

    /// Pulls (email, password) from keychain. Prompts for both on first use.
    /// Returns nil if the user cancels.
    private func loadAppleCredentials() -> (email: String, password: String)? {
        let storedEmail = (try? Keychain.get(account: Self.appleIdAccount)) ?? ""
        let storedPass  = (try? Keychain.get(account: Self.appleIdPasswordAccount)) ?? ""
        if !storedEmail.isEmpty && !storedPass.isEmpty {
            return (storedEmail, storedPass)
        }
        let alert = NSAlert()
        alert.messageText = "Save Apple ID for auto-fill"
        alert.informativeText = "Stored locally in your macOS Keychain (service: ClaudeElite). Used only when you click the Apple ID button on a sign-in page."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let stack = NSStackView(views: [])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.alignment = .leading
        let emailField = NSTextField(string: storedEmail)
        emailField.placeholderString = "you@icloud.com"
        emailField.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        let passField = NSSecureTextField(string: storedPass)
        passField.placeholderString = "Password"
        passField.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        for v in [emailField, passField] { v.translatesAutoresizingMaskIntoConstraints = false; stack.addArrangedSubview(v) }
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 60)
        alert.accessoryView = stack
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let email = emailField.stringValue.trimmingCharacters(in: .whitespaces)
        let pass  = passField.stringValue
        guard !email.isEmpty, !pass.isEmpty else { return nil }
        try? Keychain.set(email, account: Self.appleIdAccount)
        try? Keychain.set(pass,  account: Self.appleIdPasswordAccount)
        return (email, pass)
    }

    /// Inject email + password into whichever fields are visible. Triggers
    /// `input` and `change` events so React/SwiftUI-style controlled inputs
    /// notice the value. The Continue button isn't auto-clicked — the user
    /// confirms manually so we never accidentally submit on the wrong page.
    func fillAppleID() {
        guard let creds = loadAppleCredentials() else { return }
        guard let webView = controller?.webView else { return }
        let escEmail = jsEscape(creds.email)
        let escPass  = jsEscape(creds.password)
        let js = """
        (function(){
          function fire(el){ ['input','change','keyup'].forEach(t=>{ try{ el.dispatchEvent(new Event(t,{bubbles:true})); }catch(e){} }); }
          function setVal(el,v){ try{
            const setter = Object.getOwnPropertyDescriptor(el.__proto__,'value').set;
            setter.call(el, v);
          } catch(e){ el.value = v; } fire(el); }
          let filledEmail=false, filledPass=false;
          const emailSel = 'input[type="email"], input[name="accountName"], input[name="appleId"], input[id*="account_name"], input[id*="appleId"], input[autocomplete="username"]';
          document.querySelectorAll(emailSel).forEach(el => {
            if (el.offsetParent !== null) { setVal(el, '\(escEmail)'); filledEmail = true; }
          });
          const passSel = 'input[type="password"], input[name="password"], input[autocomplete="current-password"]';
          document.querySelectorAll(passSel).forEach(el => {
            if (el.offsetParent !== null) { setVal(el, '\(escPass)'); filledPass = true; }
          });
          return { email: filledEmail, password: filledPass };
        })();
        """
        webView.evaluateJavaScript(js) { result, error in
            Task { @MainActor in
                if let err = error {
                    let a = NSAlert()
                    a.messageText = "Apple ID auto-fill failed"
                    a.informativeText = err.localizedDescription
                    a.alertStyle = .warning
                    a.runModal()
                    return
                }
                let dict = (result as? [String: Bool]) ?? [:]
                let e = dict["email"] ?? false
                let p = dict["password"] ?? false
                if !e && !p {
                    let a = NSAlert()
                    a.messageText = "No fillable fields found on this page"
                    a.informativeText = "The Apple sign-in form may be inside a cross-origin iframe (which WebKit prevents JS from accessing). Try clicking Continue or Sign In to advance to the password page first, then click Apple ID again."
                    a.alertStyle = .informational
                    a.runModal()
                }
            }
        }
    }

    private func jsEscape(_ s: String) -> String {
        var out = ""
        for c in s {
            switch c {
            case "\\": out += "\\\\"
            case "'":  out += "\\'"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default:   out.append(c)
            }
        }
        return out
    }

    private var progressObservation: NSKeyValueObservation?
    private var titleObservation: NSKeyValueObservation?
    private var backObservation: NSKeyValueObservation?
    private var fwdObservation: NSKeyValueObservation?

    init(initialURL: URL) {
        self.addressText = initialURL.absoluteString
        self.displayedURL = initialURL
        super.init()
        recomputeAppleSignIn(for: initialURL)
    }

    func attach(_ webView: WKWebView) {
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.progress = wv.estimatedProgress
                self?.isLoading = wv.isLoading
            }
        }
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.pageTitle = wv.title ?? "" }
        }
        backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.canGoBack = wv.canGoBack }
        }
        fwdObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in self?.canGoForward = wv.canGoForward }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in self.isLoading = true }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            self.isLoading = false
            if let u = webView.url {
                self.displayedURL = u
                self.addressText = u.absoluteString
                self.recomputeAppleSignIn(for: u)
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.isLoading = false }
    }

    /// target=_blank links should load in this same web view rather than
    /// silently failing. Returning nil + loading the request manually keeps
    /// us inside the mini-browser session.
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    /// Hand off any response WebKit can't render (e.g. .p8, .pkg, .ipa,
    /// .dmg) to the WKDownload pipeline so we save it to ~/Downloads
    /// instead of showing a blank page or "can't display this content".
    nonisolated func webView(_ webView: WKWebView,
                             decidePolicyFor navigationResponse: WKNavigationResponse,
                             decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    nonisolated func webView(_ webView: WKWebView,
                             navigationResponse: WKNavigationResponse,
                             didBecome download: WKDownload) {
        Task { @MainActor in download.delegate = self }
    }

    nonisolated func webView(_ webView: WKWebView,
                             navigationAction: WKNavigationAction,
                             didBecome download: WKDownload) {
        Task { @MainActor in download.delegate = self }
    }

    func goToAddress() {
        var s = addressText.trimmingCharacters(in: .whitespaces)
        if !s.contains("://") { s = "https://" + s }
        if let url = URL(string: s) {
            controller?.webView.load(URLRequest(url: url))
        }
    }

    // MARK: - WKDownloadDelegate
    //
    // Saves to ~/Downloads/<suggestedFilename>, de-duping by appending
    // " (n)" before the extension if a file with that name already exists.
    // Posts a small NSAlert on completion so the user sees where it went;
    // shows the file in Finder via NSWorkspace if they hit "Show".

    nonisolated func download(_ download: WKDownload,
                              decideDestinationUsing response: URLResponse,
                              suggestedFilename: String,
                              completionHandler: @escaping (URL?) -> Void) {
        let fm = FileManager.default
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        try? fm.createDirectory(at: downloads, withIntermediateDirectories: true)

        let baseName = (suggestedFilename as NSString).deletingPathExtension
        let ext = (suggestedFilename as NSString).pathExtension
        var candidate = downloads.appendingPathComponent(suggestedFilename)
        var i = 1
        while fm.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(baseName) (\(i))" : "\(baseName) (\(i)).\(ext)"
            candidate = downloads.appendingPathComponent(name)
            i += 1
        }
        completionHandler(candidate)
        // Stash the destination on the download so we can surface it on completion.
        Task { @MainActor in self.pendingDownloads[ObjectIdentifier(download)] = candidate }
    }

    nonisolated func downloadDidFinish(_ download: WKDownload) {
        Task { @MainActor in
            let key = ObjectIdentifier(download)
            guard let dest = self.pendingDownloads.removeValue(forKey: key) else { return }
            let alert = NSAlert()
            alert.messageText = "Downloaded \(dest.lastPathComponent)"
            alert.informativeText = "Saved to \(dest.deletingLastPathComponent().path)"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "Show in Finder")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([dest])
            }
        }
    }

    nonisolated func download(_ download: WKDownload,
                              didFailWithError error: Error,
                              resumeData: Data?) {
        Task { @MainActor in
            self.pendingDownloads.removeValue(forKey: ObjectIdentifier(download))
            let alert = NSAlert()
            alert.messageText = "Download failed"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    private var pendingDownloads: [ObjectIdentifier: URL] = [:]
}

struct MiniBrowserView: View {
    @ObservedObject var state: MiniBrowserState
    let webView: WKWebView

    var body: some View {
        VStack(spacing: 0) {
            chrome
            ZStack(alignment: .top) {
                MiniWebViewRepresentable(webView: webView, onAttach: { state.attach(webView) })
                if state.isLoading {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(LinearGradient(
                                colors: [Theme.claudeOrange,
                                         Theme.claudeOrange.opacity(0.6)],
                                startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(2, geo.size.width * CGFloat(state.progress)),
                                   height: 2)
                            .animation(.easeOut(duration: 0.2), value: state.progress)
                    }
                    .frame(height: 2)
                }
            }
        }
        .background(Theme.bg)
    }

    private var chrome: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                trafficLight(.red) { state.controller?.close() }
                trafficLight(.yellow) { state.controller?.window.miniaturize(nil) }
                trafficLight(.green) { state.controller?.window.toggleFullScreen(nil) }
            }
            .padding(.leading, 12)

            HStack(spacing: 4) {
                chromeButton(system: "chevron.left", enabled: state.canGoBack) {
                    webView.goBack()
                }
                chromeButton(system: "chevron.right", enabled: state.canGoForward) {
                    webView.goForward()
                }
                chromeButton(system: state.isLoading ? "xmark" : "arrow.clockwise", enabled: true) {
                    if state.isLoading { webView.stopLoading() } else { webView.reload() }
                }
            }

            addressBar
                .frame(maxWidth: .infinity)

            // Apple ID auto-fill — only appears when the page looks like an
            // Apple sign-in form. Reads credentials from the local keychain
            // (one-time setup prompts the first time). 2FA still requires
            // approval on a trusted device — auto-fill never bypasses that.
            if state.isAppleSignIn {
                Button {
                    state.fillAppleID()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Apple ID")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.black)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Fill your stored Apple ID + password")
            }

            Button {
                NSWorkspace.shared.open(state.displayedURL)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "safari")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Safari")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(Theme.claudeOrange)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Theme.claudeOrange.opacity(0.12))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Theme.claudeOrange.opacity(0.4), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("Open this URL in Safari")
            .padding(.trailing, 12)
        }
        .padding(.vertical, 10)
        .background(
            LinearGradient(
                colors: [Theme.panelBg, Theme.cardBg],
                startPoint: .top, endPoint: .bottom)
        )
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }

    private var addressBar: some View {
        HStack(spacing: 6) {
            Image(systemName: state.displayedURL.scheme == "https" ? "lock.fill" : "globe")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(state.displayedURL.scheme == "https" ? Theme.success : Theme.dimText)
                .padding(.leading, 8)
            NativeTextField(
                placeholder: "Enter URL",
                text: Binding(get: { state.addressText },
                              set: { state.addressText = $0 }),
                onSubmit: { state.goToAddress() },
                monospaced: true,
                fontSize: 11
            )
            if !state.pageTitle.isEmpty && !state.isLoading {
                Text(state.pageTitle)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.dimText)
                    .lineLimit(1)
                    .padding(.trailing, 8)
            }
        }
        .frame(height: 26)
        .background(Theme.surfaceBg)
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Theme.border, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func chromeButton(system: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(enabled ? Theme.text : Theme.dimText.opacity(0.5))
                .frame(width: 24, height: 24)
                .background(Theme.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private enum LightColor { case red, yellow, green }

    private func trafficLight(_ color: LightColor, action: @escaping () -> Void) -> some View {
        let fill: Color
        switch color {
        case .red: fill = Color(hex: "FF5F57")
        case .yellow: fill = Color(hex: "FEBC2E")
        case .green: fill = Color(hex: "28C840")
        }
        return Button(action: action) {
            Circle()
                .fill(fill)
                .frame(width: 12, height: 12)
                .overlay(Circle().stroke(Color.black.opacity(0.18), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }
}

struct MiniWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    let onAttach: () -> Void

    func makeNSView(context: Context) -> WKWebView {
        DispatchQueue.main.async { onAttach() }
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
