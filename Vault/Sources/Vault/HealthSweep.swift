import Foundation
import SwiftUI

/// Background probe runner. Walks every set secret on a cadence appropriate
/// for that key's volatility, calls `VaultStore.recordValidation`, and
/// thereby keeps the per-row health pills fresh without user action.
///
/// Cadence policy:
///   - Bearer / API keys — every 24 hours.
///     These rotate on human timescales (months/years) and the issuer-side
///     rate limits matter; once a day is plenty of signal.
///   - `unsupported` keys — never auto-probed.
///
/// The sweep ticks on a 30-min internal timer; per key we skip if its
/// `lastCheckedAt` is within the cadence window. So the actual probe rate
/// is throttled by cadence, not by the tick rate.
@MainActor
final class HealthSweep: ObservableObject {
    static let shared = HealthSweep()

    private weak var store: VaultStore?
    private var tickTimer: Timer?

    private static func cadence(for key: String) -> TimeInterval {
        24 * 3600
    }

    func start(store: VaultStore) {
        self.store = store
        // First sweep ~10s after launch — gives the UI time to render
        // before we hit the network.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            Task { await self?.sweepDue() }
        }
        // Then re-evaluate every 30 minutes; per-key cadence does the
        // actual gating.
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.sweepDue() }
        }
    }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    /// Force a probe of every set, supported secret right now — used by
    /// "Probe all" buttons in the UI and by tests.
    func sweepAllNow() async {
        guard let store else { return }
        for entry in SecretCatalog.all {
            let v = store.values[entry.key] ?? ""
            if v.isEmpty { continue }
            await store.recordValidation(account: entry.key)
        }
    }

    /// Probe only those secrets whose last check exceeds their cadence.
    private func sweepDue() async {
        guard let store else { return }
        let now = Date()
        for entry in SecretCatalog.all {
            let v = store.values[entry.key] ?? ""
            if v.isEmpty { continue }
            let cadence = Self.cadence(for: entry.key)
            if let h = store.health[entry.key],
               now.timeIntervalSince(h.lastCheckedAt) < cadence,
               h.lastResult != .unsupported {
                continue
            }
            await store.recordValidation(account: entry.key)
            // Spread sequential probes 200ms so we don't blast every
            // issuer in a single millisecond.
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}
