import SwiftUI
import AVFoundation

struct PairingView: View {
    @Environment(MacLink.self) private var link

    @State private var mode: Mode = .scan
    @State private var showScanner = false
    @State private var manualHost = ""
    @State private var manualPort = "47821"
    @State private var manualToken = ""
    @State private var manualName = ""
    @State private var validating = false
    @State private var errorText: String?

    enum Mode: String, CaseIterable { case scan = "Scan", manual = "Manual", discover = "Discover" }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 24) {
                        header
                        Picker("Mode", selection: $mode) {
                            ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)

                        switch mode {
                        case .scan: scanSection
                        case .manual: manualSection
                        case .discover: discoverSection
                        }

                        if let errorText {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(Theme.danger)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle("Pair with Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .onAppear { link.browser.start() }
        .sheet(isPresented: $showScanner) {
            scannerSheet
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image(systemName: "mic.badge.plus")
                .font(.system(size: 52))
                .foregroundStyle(Theme.accent)
            Text("ClaudeElite Mobile")
                .font(.title2.bold())
                .foregroundStyle(Theme.textPrimary)
            Text("Connect to the ClaudeElite app on your Mac to dictate messages and browse history.")
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 12)
    }

    // MARK: Scan

    private var scanSection: some View {
        VStack(spacing: 16) {
            Text("Scan the pairing QR code shown in ClaudeElite on your Mac.")
                .font(.callout)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                errorText = nil
                showScanner = true
            } label: {
                Label("Open Scanner", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
        }
    }

    private var scannerSheet: some View {
        ZStack(alignment: .topTrailing) {
            QRScannerView { code in
                showScanner = false
                handleScanned(code)
            }
            .ignoresSafeArea()
            Button { showScanner = false } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white)
                    .padding()
            }
            VStack {
                Spacer()
                Text("Point at the QR in ClaudeElite")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(12)
                    .background(.black.opacity(0.5), in: Capsule())
                    .padding(.bottom, 60)
            }
        }
    }

    private func handleScanned(_ code: String) {
        guard let payload = PairingPayload.parse(code) else {
            errorText = "That QR code isn't a valid ClaudeElite pairing code."
            return
        }
        let creds = MacCredentials(host: payload.host, port: payload.port,
                                   token: payload.token, name: payload.name ?? "ClaudeElite Mac")
        validateAndPair(creds)
    }

    // MARK: Manual

    private var manualSection: some View {
        VStack(spacing: 14) {
            field("Host / IP", text: $manualHost, placeholder: "192.168.1.42", keyboard: .URL)
            field("Port", text: $manualPort, placeholder: "47821", keyboard: .numberPad)
            field("Token", text: $manualToken, placeholder: "bearer token (hex)", keyboard: .asciiCapable)
            field("Mac name (optional)", text: $manualName, placeholder: "My Mac", keyboard: .default)

            Button {
                connectManual()
            } label: {
                if validating { ProgressView().frame(maxWidth: .infinity) }
                else { Text("Connect").frame(maxWidth: .infinity) }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(validating || manualHost.isEmpty || manualToken.isEmpty)
        }
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(Theme.textSecondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .padding(12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(Theme.textPrimary)
        }
    }

    private func connectManual() {
        errorText = nil
        guard let port = Int(manualPort.trimmingCharacters(in: .whitespaces)) else {
            errorText = "Port must be a number."
            return
        }
        let creds = MacCredentials(host: manualHost.trimmingCharacters(in: .whitespaces),
                                   port: port,
                                   token: manualToken.trimmingCharacters(in: .whitespaces),
                                   name: manualName.isEmpty ? "ClaudeElite Mac" : manualName)
        validateAndPair(creds)
    }

    // MARK: Discover

    private var discoverSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Discovered Macs")
                    .font(.headline)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                ProgressView().scaleEffect(0.8)
            }
            if link.browser.devices.isEmpty {
                Text("Searching the local network for ClaudeElite…")
                    .font(.callout)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.vertical, 8)
            }
            ForEach(link.browser.devices) { dev in
                Button {
                    manualName = dev.name
                    if let h = dev.host { manualHost = h }
                    if let p = dev.port { manualPort = String(p) }
                    mode = .manual
                } label: {
                    HStack {
                        Image(systemName: "desktopcomputer")
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.name).foregroundStyle(Theme.textPrimary)
                            Text(dev.resolved ? "\(dev.host ?? "")  •  tap to fill" : "resolving…")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(Theme.textMuted)
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                }
            }
            Text("Bonjour discovery only fills host & port. You still need the token from the QR code or the Mac app.")
                .font(.caption2)
                .foregroundStyle(Theme.textMuted)
        }
    }

    // MARK: Validation

    private func validateAndPair(_ creds: MacCredentials) {
        validating = true
        errorText = nil
        Task {
            let ok = await link.validate(host: creds.host, port: creds.port)
            validating = false
            if ok {
                link.pair(with: creds)
            } else {
                errorText = "Couldn't reach \(creds.host):\(creds.port). Check the Mac is running ClaudeElite and on the same network."
            }
        }
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(.white)
            .padding(.vertical, 14)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.7 : 1.0),
                        in: RoundedRectangle(cornerRadius: 12))
    }
}
