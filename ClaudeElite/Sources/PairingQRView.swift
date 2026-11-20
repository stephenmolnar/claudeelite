import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// Renders a QR code for a string (the iPhone companion pairing payload).
struct QRCodeImage: View {
    let payload: String
    var side: CGFloat = 180

    var body: some View {
        if let img = Self.generate(payload) {
            Image(nsImage: img)
                .interpolation(.none)
                .resizable()
                .frame(width: side, height: side)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            RoundedRectangle(cornerRadius: 10)
                .fill(Theme.surfaceBg)
                .frame(width: side, height: side)
                .overlay(Text("QR unavailable").font(.system(size: 10)).foregroundStyle(Theme.dimText))
        }
    }

    static func generate(_ string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

/// Dashboard card: pair an iPhone running ClaudeEliteMobile. Shows the LAN
/// address, a scannable pairing QR (host + port + token), and instructions.
struct CompanionPairingCard: View {
    @Bindable var server = TicketAPIServer.shared
    @State private var revealToken = false

    private var lanIP: String { TicketAPIServer.primaryLANIPv4() ?? "127.0.0.1" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.claudeOrange)
                Text("iPhone companion")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.text)
                Spacer()
                if TicketAPIServer.lanEnabled {
                    StatusDot(label: "LAN + Bonjour", tint: Theme.success)
                } else {
                    StatusDot(label: "Loopback only", tint: Theme.warning)
                }
            }

            HStack(alignment: .top, spacing: 18) {
                VStack(spacing: 6) {
                    QRCodeImage(payload: server.pairingPayloadJSON(), side: 168)
                    Text("Scan in ClaudeEliteMobile")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dimText)
                }

                VStack(alignment: .leading, spacing: 10) {
                    pairRow("Address", "\(lanIP):\(server.port)")
                    pairRow("Bonjour", TicketAPIServer.bonjourServiceType)
                    HStack(spacing: 8) {
                        Text("TOKEN").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.dimText)
                            .frame(width: 60, alignment: .leading)
                        Text(revealToken ? server.token : String(repeating: "•", count: 24))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.text)
                            .textSelection(.enabled)
                        Button(revealToken ? "Hide" : "Reveal") { revealToken.toggle() }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.info)
                    }
                    Divider().background(Theme.divider)
                    Text("1. Open ClaudeEliteMobile on your iPhone (same Wi-Fi).\n2. Tap Pair → Scan, point at this code.\n3. Open a chat thread here, then dictate from your phone.")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.dimText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Theme.panelBg)
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
        )
    }

    private func pairRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(label.uppercased()).font(.system(size: 9, weight: .bold))
                .foregroundStyle(Theme.dimText).frame(width: 60, alignment: .leading)
            Text(value).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Theme.text).textSelection(.enabled)
        }
    }

    private struct StatusDot: View {
        let label: String; let tint: Color
        var body: some View {
            HStack(spacing: 5) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(label).font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.dimText)
            }
        }
    }
}
