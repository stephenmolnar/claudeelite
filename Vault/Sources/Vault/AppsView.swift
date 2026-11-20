import SwiftUI

struct AppsView: View {
    @State private var apps: [AppDependencyScanner.AppRef] = []
    @State private var refreshing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "square.grid.3x3.fill")
                    .foregroundColor(Theme.accent)
                Text("APPS").font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(Theme.dimText)
                Text("· \(apps.count) consumer\(apps.count == 1 ? "" : "s")")
                    .font(.system(size: 10)).foregroundColor(Theme.dimText.opacity(0.6))
                Spacer()
                Button(action: refresh) {
                    HStack(spacing: 4) {
                        if refreshing { ProgressView().scaleEffect(0.5).frame(width: 10, height: 10) }
                        Image(systemName: "arrow.clockwise").font(.system(size: 11))
                        Text("Rescan").font(.system(size: 11))
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Theme.panelBg)
            Divider().background(Theme.border)
            ScrollView([.horizontal, .vertical]) {
                grid
                    .padding(12)
            }
        }
        .background(Theme.bg)
        .onAppear { if apps.isEmpty { refresh() } }
    }

    private var grid: some View {
        let allKeys = SecretCatalog.all
        return VStack(alignment: .leading, spacing: 4) {
            // header row
            HStack(spacing: 4) {
                Color.clear.frame(width: 180)
                ForEach(allKeys) { entry in
                    VStack(spacing: 2) {
                        IssuerIcon(issuer: entry.issuer, size: 18)
                        Text(entry.key)
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundColor(Theme.dimText)
                            .rotationEffect(.degrees(-30))
                            .frame(width: 50)
                    }
                    .frame(width: 50)
                }
            }
            .padding(.bottom, 6)
            ForEach(apps) { app in
                HStack(spacing: 4) {
                    Text(app.name)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .frame(width: 180, alignment: .leading)
                    ForEach(allKeys) { entry in
                        ZStack {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(app.referencedKeys.contains(entry.key) ? Theme.success.opacity(0.25) : Theme.cardBg)
                            if app.referencedKeys.contains(entry.key) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundColor(Theme.success)
                            }
                        }
                        .frame(width: 50, height: 22)
                    }
                }
            }
        }
    }

    private func refresh() {
        refreshing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AppDependencyScanner.scan()
            DispatchQueue.main.async {
                self.apps = result
                self.refreshing = false
            }
        }
    }
}
