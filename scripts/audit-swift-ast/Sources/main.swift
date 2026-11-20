// audit-swift-ast — Swift AST scanner for the audit pipeline.
//
// Reads newline-separated file paths on stdin, walks each as Swift source via
// swift-syntax, and emits JSON findings to stdout. Schema version 2.
//
// Detects:
//   - hardcoded "Bearer …" / "Basic …" Authorization headers
//   - String concatenation (binary `+`) where any segment is a literal that,
//     joined with the rest, becomes a credential-shape match
//   - String interpolation in Authorization-shaped contexts that uses a
//     non-Vault expression (e.g. `"Bearer \(localToken)"`)
//   - UserDefaults reads of credential-named keys
//   - ProcessInfo.processInfo.environment[...] for credential-shape vars
//   - Direct `KeychainStore.{read,write,delete}` calls outside the Vault
//     target
//
// Exit codes:  0 clean, 1 findings, 2 error.

import Foundation
import SwiftSyntax
import SwiftParser

let SCHEMA = 2

// ─── findings ────────────────────────────────────────────────────────────────

struct Finding: Encodable {
    var pass: String
    var severity: String      // HIGH / MEDIUM / LOW
    var file: String
    var line: Int
    var label: String
    var snippet: String
    var fix: String
    var extra: [String: String]
}

struct ReportPayload: Encodable {
    var schema: Int
    var tool: String
    var findings: [Finding]
}

// ─── shape patterns (re-implemented in Swift to stay self-contained) ────────

let bearerLiteralRegex      = try! NSRegularExpression(pattern: #"^Bearer\s+[A-Za-z0-9._\-=+/]{20,}$"#)
let basicLiteralRegex       = try! NSRegularExpression(pattern: #"^Basic\s+[A-Za-z0-9+/=]{12,}$"#)
let mongoUriRegex           = try! NSRegularExpression(pattern: #"mongodb(\+srv)?://[^/\s<>"%\\$()]+:[^@\s<>"%\\$()]+@"#)
let secretEnvNameRegex      = try! NSRegularExpression(pattern: #"(TOKEN|KEY|SECRET|PASSWORD|PASSWD|PWD|AUTH|API)"#, options: [.caseInsensitive])
let credKeyNameRegex        = try! NSRegularExpression(pattern: #"(token|key|secret|password|pwd|auth|apiKey)"#, options: [.caseInsensitive])
// Names ending in these describe a credential (its id / location / expiry)
// rather than hold one: `push.apns.keyID`, `VAULT_TOKEN_PATH`. Mirrors
// audit_lib.py `is_credential_metadata_name`.
let credMetadataSuffixRegex = try! NSRegularExpression(pattern: #"(?:^|[._\-]|(?<=[a-z]))(?:id|ids|path|file|filename|url|dir|directory|name|names|count|enabled|expiry|expires|expiresat|header|type)$"#, options: [.caseInsensitive])
let bearerOrBasicPrefix     = try! NSRegularExpression(pattern: #"^(Bearer|Basic)\s+$"#)

// Env vars that aren't secrets (matches audit_lib.py's allowlist).
let nonSecretEnv: Set<String> = [
    "HOME", "PATH", "USER", "TMPDIR",
    "VAULT_URL", "VAULT_TOKEN_PATH",
]

func nsMatches(_ s: String, _ rx: NSRegularExpression) -> Bool {
    rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

// ─── visitor ────────────────────────────────────────────────────────────────

final class AuditVisitor: SyntaxVisitor {
    let file: String
    let isVaultTarget: Bool
    let locConverter: SourceLocationConverter
    var findings: [Finding] = []

    init(file: String, source: String, tree: SourceFileSyntax) {
        self.file = file
        // The vault package itself (apps/swift/Vault/… or <repo>/Vault/…) is
        // the one place allowed to touch KeychainStore directly.
        self.isVaultTarget = file.hasPrefix("Vault/") || file.contains("/Vault/Sources/") || file.hasPrefix("apps/swift/Vault/")
        self.locConverter = SourceLocationConverter(fileName: file, tree: tree)
        super.init(viewMode: .sourceAccurate)
    }

    func line(of node: some SyntaxProtocol) -> Int {
        let loc = node.startLocation(converter: locConverter)
        return loc.line
    }

    func emit(_ pass: String, _ severity: String, line: Int, label: String,
              snippet: String, fix: String, extra: [String: String] = [:]) {
        findings.append(Finding(
            pass: pass, severity: severity,
            file: file, line: line, label: label,
            snippet: String(snippet.prefix(140)),
            fix: fix, extra: extra
        ))
    }

    /// Collect literal string segments out of a SimpleStringLiteralExprSyntax /
    /// StringLiteralExprSyntax. Returns nil if the literal contains
    /// interpolation (mixed literal + expression).
    func resolvedLiteral(_ s: StringLiteralExprSyntax) -> String? {
        var out = ""
        for seg in s.segments {
            if let str = seg.as(StringSegmentSyntax.self) {
                out += str.content.text
            } else {
                return nil
            }
        }
        return out
    }

    /// Walk a binary `+` expression tree and return ([resolvedSegments], allLiteral).
    /// allLiteral is false if any segment is a non-literal expression (in
    /// which case we still return the literal portions for shape matching).
    func collectConcat(_ expr: ExprSyntax, into segments: inout [String], allLiteral: inout Bool) {
        if let inf = expr.as(InfixOperatorExprSyntax.self),
           let op = inf.operator.as(BinaryOperatorExprSyntax.self),
           op.operator.text == "+" {
            collectConcat(inf.leftOperand, into: &segments, allLiteral: &allLiteral)
            collectConcat(inf.rightOperand, into: &segments, allLiteral: &allLiteral)
            return
        }
        if let lit = expr.as(StringLiteralExprSyntax.self) {
            if let resolved = resolvedLiteral(lit) {
                segments.append(resolved)
                return
            }
        }
        allLiteral = false
        segments.append("<x>")
    }

    // MARK: - String literal visit (catches direct hardcoded headers)

    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        guard let resolved = resolvedLiteral(node) else {
            return .visitChildren
        }
        let ln = line(of: node)
        if nsMatches(resolved, bearerLiteralRegex) {
            emit("PASS 5", "HIGH", line: ln,
                 label: "ast-bearer-literal",
                 snippet: "\"" + String(resolved.prefix(80)) + "\"",
                 fix: "Replace with `\"Bearer \\(Vault.<key>.rawValue)\"`.")
        } else if nsMatches(resolved, basicLiteralRegex) {
            emit("PASS 5", "HIGH", line: ln,
                 label: "ast-basic-literal",
                 snippet: "\"" + String(resolved.prefix(80)) + "\"",
                 fix: "Replace with the base64-encoded `Vault.<key>.rawValue` at request time.")
        } else if nsMatches(resolved, mongoUriRegex) {
            emit("PASS 5", "HIGH", line: ln,
                 label: "ast-mongo-uri-with-creds",
                 snippet: String(resolved.prefix(80)),
                 fix: "Compose via `Vault.mongoStagingURI`.")
        }

        // Interpolation case: if ANY segment is non-literal AND the literal
        // prefix is "Bearer " or "Basic ", that's an Authorization header
        // built from a non-Vault value (or a Vault value that's already
        // covered — we exempt Vault interpolations in the visitor below).
        if node.segments.count >= 2 {
            // First segment should be a literal "Bearer " / "Basic "
            if let first = node.segments.first?.as(StringSegmentSyntax.self),
               nsMatches(first.content.text, bearerOrBasicPrefix) {
                // Inspect the next interpolation node — if it's a member access
                // ending in `Vault.<key>.rawValue`, allow. Otherwise flag.
                let allowed = node.segments.contains { seg in
                    if let exp = seg.as(ExpressionSegmentSyntax.self) {
                        let text = exp.expressions.description
                        return text.contains("Vault.") && text.contains(".rawValue")
                    }
                    return false
                }
                if !allowed {
                    emit("PASS 5", "HIGH", line: ln,
                         label: "ast-bearer-interpolation-non-vault",
                         snippet: node.description.trimmingCharacters(in: .whitespacesAndNewlines),
                         fix: "Authorization header must interpolate `Vault.<key>.rawValue`, not a local variable that may itself be a literal.")
                }
            }
        }
        return .visitChildren
    }

    // MARK: - Binary `+` concat visit

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard let op = node.operator.as(BinaryOperatorExprSyntax.self),
              op.operator.text == "+" else {
            return .visitChildren
        }
        // Only top-level `+` (parent isn't itself a `+`)
        if let parent = node.parent?.as(InfixOperatorExprSyntax.self),
           let pop = parent.operator.as(BinaryOperatorExprSyntax.self),
           pop.operator.text == "+" {
            return .visitChildren
        }
        var segs: [String] = []
        var allLiteral = true
        collectConcat(ExprSyntax(node), into: &segs, allLiteral: &allLiteral)
        let synth = segs.joined()
        let ln = line(of: node)
        // PASS 1+2 shape match against the synthesized string
        if nsMatches(synth, bearerLiteralRegex) {
            emit("PASS 5", "HIGH", line: ln,
                 label: "ast-concat-bearer-literal",
                 snippet: synth.prefix(120) + (segs.count > 1 ? " (concat)" : ""),
                 fix: "Don't construct an Authorization header across literals. Use `Vault.<key>.rawValue` directly.")
        } else if nsMatches(synth, mongoUriRegex) {
            emit("PASS 5", "HIGH", line: ln,
                 label: "ast-concat-mongo-uri",
                 snippet: synth.prefix(120) + " (concat)",
                 fix: "Compose via `Vault.mongoStagingURI`.")
        }
        return .visitChildren
    }

    // MARK: - Subscript (UserDefaults / ProcessInfo env) reads

    override func visit(_ node: SubscriptCallExprSyntax) -> SyntaxVisitorContinueKind {
        // Looking for: ProcessInfo.processInfo.environment["..."]
        let calleeText = node.calledExpression.description
        if calleeText.contains("processInfo.environment") {
            for arg in node.arguments {
                if let lit = arg.expression.as(StringLiteralExprSyntax.self),
                   let resolved = resolvedLiteral(lit) {
                    if nonSecretEnv.contains(resolved) || nsMatches(resolved, credMetadataSuffixRegex) { continue }
                    if nsMatches(resolved, secretEnvNameRegex) {
                        let ln = line(of: node)
                        emit("PASS 5", "MEDIUM", line: ln,
                             label: "ast-env-credential-read",
                             snippet: "ProcessInfo.processInfo.environment[\"\(resolved)\"]",
                             fix: "Read directly via `Vault.<key>.rawValue` — don't go through env.")
                    }
                }
            }
        }
        return .visitChildren
    }

    // MARK: - Function calls (UserDefaults.string(forKey:), KeychainStore)

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let calleeText = node.calledExpression.description
        // UserDefaults.standard.string(forKey: "x_auth_token")
        if calleeText.hasSuffix("UserDefaults.standard.string") ||
           calleeText.contains(".UserDefaults.standard.string") {
            for arg in node.arguments where arg.label?.text == "forKey" {
                if let lit = arg.expression.as(StringLiteralExprSyntax.self),
                   let resolved = resolvedLiteral(lit),
                   nsMatches(resolved, credKeyNameRegex),
                   !nsMatches(resolved, credMetadataSuffixRegex) {
                    emit("PASS 5", "MEDIUM", line: line(of: node),
                         label: "ast-userDefaults-cred",
                         snippet: "UserDefaults.standard.string(forKey: \"\(resolved)\")",
                         fix: "Replace with `Vault.<key>.rawValue` (add to inventory.json scope if needed).")
                }
            }
        }
        // KeychainStore.read / .write / .delete outside Vault
        if !isVaultTarget {
            if calleeText.hasPrefix("KeychainStore.") || calleeText.contains(".KeychainStore.") {
                let ops = ["read", "write", "delete"]
                for op in ops where calleeText.hasSuffix("KeychainStore.\(op)") {
                    emit("PASS 5", "MEDIUM", line: line(of: node),
                         label: "ast-keychain-store-direct",
                         snippet: calleeText,
                         fix: "Apps must read via `Vault.<key>.rawValue` (Unix socket), not `KeychainStore` directly.")
                }
            }
        }
        return .visitChildren
    }
}

// ─── runner ──────────────────────────────────────────────────────────────────

func processFile(_ rel: String, root: URL) -> [Finding] {
    let url = root.appendingPathComponent(rel)
    guard let data = try? Data(contentsOf: url),
          let source = String(data: data, encoding: .utf8) else {
        return []
    }
    let tree = Parser.parse(source: source)
    let v = AuditVisitor(file: rel, source: source, tree: tree)
    v.walk(tree)
    return v.findings
}

func main() -> Int32 {
    let args = CommandLine.arguments
    let wantJSON = args.contains("--json")
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    let input = String(data: stdinData, encoding: .utf8) ?? ""
    let files = input.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }

    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

    var all: [Finding] = []
    for rel in files {
        // Skip our own tool's sources (avoid self-flagging on documented patterns)
        if rel.hasPrefix("scripts/audit-swift-ast/") { continue }
        if rel.hasPrefix("tests/fixtures/") && !rel.hasPrefix("tests/fixtures/swift_ast") {
            // Other fixtures are exercised via the test harness explicitly
            continue
        }
        all += processFile(String(rel), root: cwd)
    }

    let payload = ReportPayload(schema: SCHEMA, tool: "audit-swift-ast", findings: all)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if wantJSON, let data = try? enc.encode(payload),
       let s = String(data: data, encoding: .utf8) {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
    } else {
        // Human output for direct invocation
        for f in all {
            print("\(f.severity)  \(f.file):\(f.line)  [\(f.label)]")
            print("        \(f.snippet)")
            print("  fix:  \(f.fix)")
        }
    }
    let high = all.contains { $0.severity == "HIGH" }
    let medium = all.contains { $0.severity == "MEDIUM" }
    return (high || medium) ? 1 : 0
}

exit(main())
