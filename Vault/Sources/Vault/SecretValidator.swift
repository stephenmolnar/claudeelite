import Foundation

/// Per-key live-validation hooks. The GUI calls `validate(key:value:)`
/// either before saving a new value or via the row's "Test now" button to
/// probe an already-stored secret. Each validator hits an inexpensive,
/// idempotent endpoint that returns 2xx iff the credential is currently
/// accepted by the issuer. Anything we can't programmatically test (mongo
/// passwords, GA service-account JSON's signing material, login
/// password, plain URL strings, etc.) returns `.unsupported` so the UI can
/// show a neutral status without false negatives.
///
/// Implementation notes:
///   - All requests use a 6-second timeout; expired creds typically 401
///     fast.
///   - We never log or store the value; only the result enum is returned.
///   - Twitter v2 endpoint is documented and stable. The x.com web-bearer
///     test hits the same `guest/activate.json` path the SPA uses to mint
///     a guest token; it accepts ANY valid web-bearer including the
///     anonymous one Twitter cycles, which is what we want — we're checking
///     "will this get past the auth gate," not "does this represent a
///     particular user."

import os.log

enum SecretValidator {

    enum Result: Equatable {
        case ok(detail: String)         // 200, value accepted
        case bad(detail: String)        // 401/403/etc — definitely rejected
        case error(detail: String)      // network failure / unparseable
        case unsupported                // no programmatic check available

        var isFailure: Bool {
            if case .bad = self { return true }
            return false
        }
    }

    /// Validate a secret. `lookup` reads sibling secrets for probes that
    /// need more than one credential; it defaults to returning nil.
    static func validate(key: String, value: String,
                         lookup: (String) -> String? = { _ in nil }) async -> Result {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return .bad(detail: "empty") }

        switch key {
        case "twitterBearerToken":     return await checkTwitterAPI(token: v)
        case "githubToken":            return await checkGitHub(token: v)
        case "etherscanApiKey":        return await checkEtherscan(key: v)
        case "youtubeApiKey":          return await checkYouTube(key: v)
        case "cmcApiKey":              return await checkCMC(key: v)
        case "figmaToken":             return await checkFigma(token: v)
        case "discordBotToken":        return await checkDiscordBot(token: v)
        case "telegramBotToken":       return await checkTelegramBot(token: v)
        case "ahrefsApiKey":           return await checkAhrefs(key: v)
        default:
            return .unsupported
        }
    }

    // MARK: - per-issuer probes

    private static func checkTwitterAPI(token: String) async -> Result {
        guard let url = URL(string: "https://api.twitter.com/2/users/by/username/twitter?user.fields=id") else {
            return .error(detail: "bad URL")
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return await probe(req: req, expect: { code, _ in
            code == 200 ? "Twitter v2 user lookup ok" : "Twitter v2 returned \(code)"
        })
    }

    private static func checkGitHub(token: String) async -> Result {
        guard let url = URL(string: "https://api.github.com/user") else { return .error(detail: "bad URL") }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return await probe(req: req, expect: { code, body in
            guard code == 200 else { return "GitHub /user returned \(code)" }
            // Use NSRegularExpression so we can pull capture group 1
            // directly. The previous .split(separator:"\"")[3] crashed
            // because Swift's split omits empty subsequences by default —
            // for `"login": "octocat"` the result has only 3 elements.
            if let s = String(data: body, encoding: .utf8) {
                let rx = try? NSRegularExpression(pattern: #""login"\s*:\s*"([^"]+)""#)
                let range = NSRange(s.startIndex..., in: s)
                if let m = rx?.firstMatch(in: s, range: range),
                   m.numberOfRanges >= 2,
                   let g1 = Range(m.range(at: 1), in: s) {
                    return "GitHub login=\(s[g1])"
                }
            }
            return "GitHub 200 (no login parsed)"
        })
    }

    private static func checkEtherscan(key: String) async -> Result {
        guard let enc = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.etherscan.io/api?module=stats&action=ethsupply&apikey=\(enc)") else {
            return .error(detail: "bad URL")
        }
        return await probe(req: URLRequest(url: url, timeoutInterval: 6), expect: { code, body in
            guard code == 200 else { return "Etherscan returned \(code)" }
            if let s = String(data: body, encoding: .utf8) {
                if s.contains("\"status\":\"1\"") { return "Etherscan supply lookup ok" }
                if s.contains("Invalid API Key") { return "Etherscan: Invalid API Key" }
            }
            return "Etherscan 200 (status field missing)"
        })
    }

    private static func checkYouTube(key: String) async -> Result {
        guard let enc = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.googleapis.com/youtube/v3/search?part=id&q=test&maxResults=1&key=\(enc)") else {
            return .error(detail: "bad URL")
        }
        return await probe(req: URLRequest(url: url, timeoutInterval: 6), expect: { code, _ in
            switch code {
            case 200: return "YouTube Data API ok"
            case 400, 403: return "YouTube returned \(code) (key invalid or quota exceeded)"
            default: return "YouTube returned \(code)"
            }
        })
    }

    private static func checkCMC(key: String) async -> Result {
        guard let url = URL(string: "https://pro-api.coinmarketcap.com/v1/key/info") else { return .error(detail: "bad URL") }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(key, forHTTPHeaderField: "X-CMC_PRO_API_KEY")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return await probe(req: req, expect: { code, body in
            guard code == 200 else { return "CMC key/info returned \(code)" }
            if let s = String(data: body, encoding: .utf8), s.contains("\"plan\"") {
                return "CMC key/info ok"
            }
            return "CMC 200 (no plan field)"
        })
    }

    private static func checkFigma(token: String) async -> Result {
        guard let url = URL(string: "https://api.figma.com/v1/me") else { return .error(detail: "bad URL") }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(token, forHTTPHeaderField: "X-Figma-Token")
        return await probe(req: req, expect: { code, body in
            guard code == 200 else { return "Figma /me returned \(code)" }
            if let s = String(data: body, encoding: .utf8), s.contains("\"email\"") {
                return "Figma /me ok"
            }
            return "Figma 200"
        })
    }

    private static func checkDiscordBot(token: String) async -> Result {
        guard let url = URL(string: "https://discord.com/api/v10/users/@me") else { return .error(detail: "bad URL") }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Bot \(token)", forHTTPHeaderField: "Authorization")
        return await probe(req: req, expect: { code, body in
            guard code == 200 else { return "Discord /users/@me returned \(code)" }
            if let s = String(data: body, encoding: .utf8),
               let name = firstCaptureGroup(in: s, pattern: #""username"\s*:\s*"([^"]+)""#) {
                return "Discord bot=\(name)"
            }
            return "Discord 200"
        })
    }

    private static func checkTelegramBot(token: String) async -> Result {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/getMe") else { return .error(detail: "bad URL") }
        return await probe(req: URLRequest(url: url, timeoutInterval: 6), expect: { code, body in
            guard code == 200 else { return "Telegram getMe returned \(code)" }
            if let s = String(data: body, encoding: .utf8), s.contains("\"ok\":true") {
                if let name = firstCaptureGroup(in: s, pattern: #""username"\s*:\s*"([^"]+)""#) {
                    return "Telegram bot=@\(name)"
                }
                return "Telegram getMe ok"
            }
            return "Telegram 200 but ok:false"
        })
    }

    /// Pull the first regex capture group out of `s`, or nil. Used by the
    /// JSON-field probes above; the prior `.split(separator: "\"")[3]`
    /// approach crashed because `split` omits empty subsequences and the
    /// resulting array is shorter than expected for some payloads (INC-b613
    /// follow-up: GitHub + Telegram + Discord all had the same index OOB).
    private static func firstCaptureGroup(in s: String, pattern: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(s.startIndex..., in: s)
        guard let m = rx.firstMatch(in: s, range: range),
              m.numberOfRanges >= 2,
              let g1 = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[g1])
    }

    private static func checkAhrefs(key: String) async -> Result {
        guard let url = URL(string: "https://api.ahrefs.com/v3/subscription-info/limits-and-usage") else {
            return .error(detail: "bad URL")
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return await probe(req: req, expect: { code, _ in
            switch code {
            case 200: return "ahrefs subscription-info ok"
            case 401: return "ahrefs returned 401 (invalid token)"
            case 403: return "ahrefs returned 403 (no API plan or insufficient tier)"
            default:  return "ahrefs returned \(code)"
            }
        })
    }



    // MARK: - shared probe

    private static func probe(req: URLRequest, expect: (Int, Data) -> String) async -> Result {
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let detail = expect(code, data)
            if (200..<300).contains(code) { return .ok(detail: detail) }
            return .bad(detail: detail)
        } catch {
            return .error(detail: "\(error.localizedDescription)")
        }
    }
}
