import Foundation
import Observation

/// Keeps the local emails index + markdown corpus fresh across every mailbox
/// stored in Vault (category `mail`). Fetches the newest N messages per account
/// via Python's imaplib (same reliable path the Mail app uses), upserts them
/// into `EmailStore`, then regenerates the on-disk corpus agents search.
@MainActor
@Observable
final class EmailSync {
    static let shared = EmailSync()

    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    private var timer: Timer?

    /// Begin periodic syncing. Idempotent — safe to call once at launch.
    func start() {
        // No real mailbox traffic while demo mode is on — the Sources pane
        // reads seeded demo mail instead.
        guard !DemoMode.isActive else { return }
        guard timer == nil else { return }
        Task { await self.syncAll() }
        // Poll for "always-fresh" mail. 3 min balances freshness vs. IMAP load.
        let t = Timer(timeInterval: 180, repeats: true) { [weak self] _ in
            Task { await self?.syncAll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func syncAll() async {
        guard ContextSources.emailEnabled, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        var accounts = EmailCredStore.accounts()
        for v in await Secrets.mailAccounts() where !accounts.contains(where: { $0.email == v.email }) {
            accounts.append(v)
        }
        guard !accounts.isEmpty else {
            lastError = "No mailboxes configured. Add one in Context Sources (email + app-password)."
            return
        }
        let limit = ContextSources.perAccountLimit
        var collected: [EmailRecord] = []
        var errors: [String] = []
        for acct in accounts {
            do {
                let recs = try await fetchNewest(email: acct.email, password: acct.password, limit: limit)
                collected.append(contentsOf: recs)
            } catch {
                errors.append("\(acct.email): \(error.localizedDescription)")
            }
        }
        if !collected.isEmpty { EmailStore.shared.upsert(collected) }
        EmailStore.shared.prune(perAccount: limit)
        regenerateCorpus()
        lastSync = Date()
        lastError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    // MARK: - IMAP fetch (Python imaplib, off the main thread)

    private func fetchNewest(email: String, password: String, limit: Int) async throws -> [EmailRecord] {
        let host = Self.imapHost(for: email)
        let script = Self.pythonScript(host: host, port: 993, user: email, password: password, limit: limit)
        let output = try await Self.runPython(script)
        guard let data = output.data(using: .utf8) else { return [] }
        if let err = (try? JSONSerialization.jsonObject(with: data)) as? [String: String], let m = err["error"] {
            throw NSError(domain: "EmailSync", code: 1, userInfo: [NSLocalizedDescriptionKey: m])
        }
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        let now = Date()
        return arr.map { item in
            let uid = item["uid"] as? Int ?? 0
            let text = Self.plainText(item)
            let subject = (item["subject"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return EmailRecord(
                id: "\(email)#\(uid)", account: email, uid: uid,
                fromAddr: item["from"] as? String ?? "", subject: subject.isEmpty ? "(no subject)" : subject,
                date: Self.parseDate(item["date"] as? String ?? "") ?? now,
                snippet: String(text.prefix(240)), body: text, fetchedAt: now)
        }
    }

    private static func imapHost(for email: String) -> String {
        let domain = email.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
        switch domain {
        case "gmail.com", "googlemail.com": return "imap.gmail.com"
        case "outlook.com", "hotmail.com", "live.com": return "outlook.office365.com"
        case "yahoo.com": return "imap.mail.yahoo.com"
        case "icloud.com", "me.com": return "imap.mail.me.com"
        default: return domain.isEmpty ? "imap.gmail.com" : "imap.\(domain)"
        }
    }

    private static func plainText(_ item: [String: Any]) -> String {
        let text = (item["text_body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        // Fall back to a crude HTML strip if only an HTML part exists.
        let html = item["html_body"] as? String ?? ""
        guard !html.isEmpty else { return "" }
        let stripped = html
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\n\\s*\\n\\s*\\n+", with: "\n\n", options: .regularExpression)
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss z",
                    "dd MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z (z)"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    private static func pythonScript(host: String, port: Int, user: String, password: String, limit: Int) -> String {
        let u = user.replacingOccurrences(of: "'", with: "\\'")
        let p = password.replacingOccurrences(of: "'", with: "\\'")
        return """
        import imaplib, email, json, sys
        from email.header import decode_header
        def dh(v):
            if v is None: return ""
            out = []
            for b, enc in decode_header(v):
                out.append(b.decode(enc or 'utf-8', errors='replace') if isinstance(b, bytes) else b)
            return ''.join(out)
        try:
            m = imaplib.IMAP4_SSL('\(host)', \(port))
            m.login('\(u)', '\(p)')
            box = '"[Gmail]/All Mail"' if 'gmail' in '\(host)'.lower() else 'INBOX'
            status, _ = m.select(box)
            if status != 'OK':
                m.select('INBOX')
            status, data = m.search(None, 'ALL')
            ids = data[0].split() if (status == 'OK' and data and data[0]) else []
            ids = ids[-\(limit):]
            res = []
            for eid in ids:
                st, md = m.fetch(eid, '(RFC822)')
                if st != 'OK' or not md or not md[0]: continue
                msg = email.message_from_bytes(md[0][1])
                html, text = '', ''
                if msg.is_multipart():
                    for part in msg.walk():
                        ct = part.get_content_type()
                        if ct == 'text/plain' and not text:
                            pl = part.get_payload(decode=True)
                            if pl: text = pl.decode('utf-8', errors='replace')
                        elif ct == 'text/html' and not html:
                            pl = part.get_payload(decode=True)
                            if pl: html = pl.decode('utf-8', errors='replace')
                else:
                    pl = msg.get_payload(decode=True)
                    if pl:
                        body = pl.decode('utf-8', errors='replace')
                        if msg.get_content_type() == 'text/html': html = body
                        else: text = body
                res.append({'uid': int(eid), 'from': dh(msg.get('From','')),
                            'subject': dh(msg.get('Subject','')), 'date': msg.get('Date',''),
                            'html_body': html, 'text_body': text})
            m.logout()
            print(json.dumps(res))
        except Exception as e:
            print(json.dumps({'error': str(e)}), file=sys.stderr); sys.exit(1)
        """
    }

    private static func runPython(_ script: String) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                proc.arguments = ["-c", script]
                let out = Pipe(); let err = Pipe()
                proc.standardOutput = out; proc.standardError = err
                do {
                    try proc.run(); proc.waitUntilExit()
                    if proc.terminationStatus != 0 {
                        let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "unknown"
                        // The python error branch prints JSON to stderr; surface it.
                        cont.resume(returning: e)
                    } else {
                        cont.resume(returning: String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
                    }
                } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: - Markdown corpus (what agents actually search)

    private func regenerateCorpus() {
        let dir = ContextSources.emailCorpusDir
        let fm = FileManager.default
        // Clear stale files so the corpus always reflects the freshest N.
        if let existing = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for f in existing where f.pathExtension == "md" { try? fm.removeItem(at: f) }
        }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        for r in EmailStore.shared.emails {
            let acct = r.account.replacingOccurrences(of: "@", with: "_at_")
            let safeSubj = r.subject
                .replacingOccurrences(of: "[^A-Za-z0-9 _-]", with: "", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "-")
            let name = "\(df.string(from: r.date))_\(acct)_\(safeSubj.prefix(60)).md"
            let md = """
            ---
            account: \(r.account)
            from: \(r.fromAddr)
            subject: \(r.subject)
            date: \(r.date)
            ---

            \(r.body)
            """
            try? md.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
}
