import Foundation
import SwiftUI
import VaultCore

@MainActor
final class VaultStore: ObservableObject {
    @Published private(set) var values: [String: String] = [:]
    @Published private(set) var rotatedAt: [String: Date] = [:]
    /// Per-key health snapshot. Updated by inline "Test now" clicks AND by
    /// the background sweep in App.swift. Persisted across launches so the
    /// UI shows last-known status immediately on open without re-probing
    /// every issuer.
    @Published private(set) var health: [String: SecretHealth] = [:]
    @Published var lastImportSummary: String? = nil

    private let rotationKey = "vault.rotatedAt"
    private let healthKey   = "vault.health"

    init() {
        loadAll()
        loadRotation()
        loadHealth()
    }

    func loadAll() {
        var dict: [String: String] = [:]
        for entry in SecretCatalog.all {
            dict[entry.key] = KeychainStore.read(account: entry.key) ?? ""
        }
        for account in KeychainStore.allAccounts() where dict[account] == nil {
            dict[account] = KeychainStore.read(account: account) ?? ""
        }
        values = dict
    }

    func save(account: String, value: String, note: String? = nil) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let prior = values[account] ?? ""
        if KeychainStore.write(account: account, value: trimmed) {
            values[account] = trimmed
            let isRotation = !prior.isEmpty && prior != trimmed
            rotatedAt[account] = Date()
            saveRotation()
            AuditLog.shared.record(isRotation ? "rotate" : "write", account: account, note: note)
        }
    }

    func delete(account: String) {
        // User-initiated single-item delete from the Secrets tab.
        // Flip the destructive flag immediately before, reset right after.
        // Any other caller that hits KeychainStore.delete will hit the
        // preconditionFailure guard. See ticket INC-b613.
        KeychainStore.allowDestructiveMigration = true
        let ok = KeychainStore.delete(account: account)
        KeychainStore.allowDestructiveMigration = false
        if ok {
            values[account] = ""
            rotatedAt[account] = nil
            health[account] = nil
            saveRotation()
            saveHealth()
            AuditLog.shared.record("delete", account: account)
        }
    }

    /// Run the per-key validator and persist the result. Used by inline
    /// "Test now" buttons AND the background sweep. The lookup closure
    /// passes sibling secret values so combined probes (X session triple)
    /// can read the other halves of the bundle.
    func recordValidation(account: String) async {
        guard !Demo.on else { return }
        let value = values[account] ?? ""
        let result = await SecretValidator.validate(
            key: account,
            value: value,
            lookup: { [weak self] siblingKey in self?.values[siblingKey] }
        )
        applyValidation(account: account, result: result)
    }

    /// Apply a probe result already obtained elsewhere (e.g. from the
    /// EditSheet's pre-save check using the draft value).
    func applyValidation(account: String, result: SecretValidator.Result) {
        var entry = health[account] ?? SecretHealth(
            lastCheckedAt: Date(),
            lastResult: .unsupported,
            lastDetail: "",
            consecutiveFailures: 0
        )
        entry.lastCheckedAt = Date()
        switch result {
        case .ok(let d):
            entry.lastResult = .ok
            entry.lastDetail = d
            entry.consecutiveFailures = 0
        case .bad(let d):
            entry.lastResult = .bad
            entry.lastDetail = d
            entry.consecutiveFailures += 1
        case .error(let d):
            entry.lastResult = .error
            entry.lastDetail = d
            // Don't bump consecutiveFailures — network errors are
            // transient and shouldn't escalate the rotation banner.
        case .unsupported:
            entry.lastResult = .unsupported
            entry.lastDetail = "no programmatic check available"
            entry.consecutiveFailures = 0
        }
        health[account] = entry
        saveHealth()
        AuditLog.shared.record("validate", account: account, note: "\(entry.lastResult.rawValue): \(entry.lastDetail)")
    }

    func wipeAll() {
        for account in values.keys {
            KeychainStore.allowDestructiveMigration = true
            _ = KeychainStore.delete(account: account)
            KeychainStore.allowDestructiveMigration = false
            AuditLog.shared.record("delete", account: account, note: "wipe-all")
        }
        values = [:]
        rotatedAt = [:]
        saveRotation()
    }

    private func loadRotation() {
        if let data = Demo.defaults.data(forKey: rotationKey),
           let dict = try? JSONDecoder().decode([String: Date].self, from: data) {
            rotatedAt = dict
        }
    }

    private func saveRotation() {
        if let data = try? JSONEncoder().encode(rotatedAt) {
            Demo.defaults.set(data, forKey: rotationKey)
        }
    }

    private func loadHealth() {
        if let data = Demo.defaults.data(forKey: healthKey),
           let dict = try? JSONDecoder().decode([String: SecretHealth].self, from: data) {
            health = dict
        }
    }

    private func saveHealth() {
        if let data = try? JSONEncoder().encode(health) {
            Demo.defaults.set(data, forKey: healthKey)
        }
    }
}

/// Per-key health snapshot persisted in UserDefaults. The four-state result
/// mirrors `SecretValidator.Result` minus the associated values, since we
/// stash the human-readable detail in `lastDetail`.
struct SecretHealth: Codable, Equatable {
    var lastCheckedAt: Date
    var lastResult: HealthResult
    var lastDetail: String
    var consecutiveFailures: Int

    enum HealthResult: String, Codable, Equatable {
        case ok, bad, error, unsupported
    }

    /// Time since the last probe — used to decide whether to mark the row
    /// as "stale" (probe ok but ageing) in the UI.
    var staleness: TimeInterval { Date().timeIntervalSince(lastCheckedAt) }
}
