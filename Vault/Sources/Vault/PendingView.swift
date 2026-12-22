import SwiftUI
import Socket
import VaultCore

/// Secrets other apps submitted and asked Vault
/// to keep. They wait in the daemon's memory until approved here — Vault.app
/// stays the only process that writes the keychain.
@MainActor
final class PendingStore: ObservableObject {
    static let shared = PendingStore()

    @Published private(set) var items: [ScanWire.PendingItem] = []
    @Published private(set) var lastError: String?

    private var timer: Timer?
    private let config = SocketClientConfig(
        socketPath: VaultWire.socketPath,
        expectedServerBundleID: VaultWire.expectedServerBundleID,
        teamID: "W2R9K924TP"
    )

    func start() {
        if Demo.on { items = Demo.pending; return }
        guard timer == nil else { return }
        Task { await refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func refresh() async {
        let cfg = config
        let result: Result<[ScanWire.PendingItem], Error> = await Task.detached(priority: .utility) {
            do {
                let req = Socket.Wire.Request(op: VaultWire.Op.pendingList, request_id: UUID().uuidString)
                let resp = try Socket.SocketClient.send(req, config: cfg)
                guard resp.ok, let p = resp.payload else {
                    return .failure(NSError(domain: "vault", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: resp.error ?? "pending_list failed"]))
                }
                return .success(try JSONDecoder().decode(ScanWire.PendingListResponse.self, from: p).items)
            } catch { return .failure(error) }
        }.value
        switch result {
        case .success(let list):
            if list.map(\.stage_id) != items.map(\.stage_id) { items = list }
            lastError = nil
        case .failure(let e):
            lastError = "\(e.localizedDescription)"
        }
    }

    func resolve(_ item: ScanWire.PendingItem, stored: Bool, key: String?) async {
        if Demo.on { items.removeAll { $0.stage_id == item.stage_id }; return }
        let cfg = config
        let body = ScanWire.PendingResolveRequest(stage_id: item.stage_id, stored: stored, key: key)
        _ = await Task.detached(priority: .userInitiated) {
            guard let d = try? JSONEncoder().encode(body) else { return false }
            let req = Socket.Wire.Request(op: VaultWire.Op.pendingResolve, request_id: UUID().uuidString, payload: d)
            return (try? Socket.SocketClient.send(req, config: cfg).ok) ?? false
        }.value
        items.removeAll { $0.stage_id == item.stage_id }
    }
}

struct PendingSection: View {
    @EnvironmentObject var store: VaultStore
    @ObservedObject var pending = PendingStore.shared

    var body: some View {
        if !pending.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full.fill").foregroundColor(Theme.vaultGold)
                    Text("WAITING FOR APPROVAL · \(pending.items.count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(Theme.vaultGold)
                    Spacer()
                }
                ForEach(pending.items) { item in
                    PendingRow(item: item)
                }
            }
            .padding(12)
            .background(Theme.vaultGold.opacity(0.06))
            .overlay(Rectangle().fill(Theme.border).frame(height: 1), alignment: .bottom)
        }
    }
}

private struct PendingRow: View {
    @EnvironmentObject var store: VaultStore
    let item: ScanWire.PendingItem
    @State private var key: String = ""
    @State private var reveal = false
    @State private var busy = false

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var keyValid: Bool { trimmedKey.range(of: "^[A-Za-z][A-Za-z0-9_.-]*$", options: .regularExpression) != nil }
    private var collides: Bool { !(store.values[trimmedKey] ?? "").isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(item.kind.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Theme.accent.opacity(0.15)).foregroundColor(Theme.accent).cornerRadius(3)
                if !item.issuer.isEmpty {
                    Text(item.issuer).font(.system(size: 10)).foregroundColor(Theme.dimText)
                }
                Spacer()
                Text("from \(item.app)").font(.system(size: 9, design: .monospaced)).foregroundColor(Theme.dimText.opacity(0.7))
            }
            if !item.note.isEmpty {
                Text(item.note).font(.system(size: 11)).foregroundColor(Theme.text.opacity(0.8))
            }
            Text(item.source).font(.system(size: 10)).foregroundColor(Theme.dimText).lineLimit(2)
            HStack(spacing: 8) {
                Text(reveal ? item.value : String(repeating: "•", count: min(item.value.count, 24)))
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(Theme.text)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Button(action: { reveal.toggle() }) {
                    Image(systemName: reveal ? "eye.slash" : "eye").font(.system(size: 10))
                }.buttonStyle(.plain).foregroundColor(Theme.dimText)
            }
            HStack(spacing: 8) {
                TextField("Key name", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: 260)
                if collides {
                    Text("a secret with this name exists — pick another")
                        .font(.system(size: 10)).foregroundColor(Theme.warning)
                }
                Spacer()
                Button("Reject") {
                    busy = true
                    Task { await PendingStore.shared.resolve(item, stored: false, key: nil) }
                }
                .disabled(busy)
                Button("Save to Vault") {
                    busy = true
                    store.save(account: trimmedKey, value: item.value, note: "approved from \(item.app)")
                    let saved = !(store.values[trimmedKey] ?? "").isEmpty
                    Task { await PendingStore.shared.resolve(item, stored: saved, key: saved ? trimmedKey : nil) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || !keyValid || collides)
            }
        }
        .padding(10)
        .background(Theme.cardBg)
        .cornerRadius(6)
        .onAppear { if key.isEmpty { key = item.suggested_key } }
    }
}
