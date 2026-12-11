import Photos
import SwiftUI
import UIKit

enum PixelVaultTab: Hashable {
    case home
    case activity
    case settings
}

enum LibraryBackupPhase: Equatable {
    case noPermission(PHAuthorizationStatus)
    case scanning
    case scanPending
    case emptyLibrary
    case syncing
    case readyToBackup(pending: Int)
    case completed(total: Int)

    @MainActor
    static func resolve(engine: SyncEngine) -> LibraryBackupPhase {
        let auth = engine.authorizationStatus
        if auth != .authorized && auth != .limited {
            return .noPermission(auth)
        }
        if engine.isSyncing {
            return .syncing
        }
        if engine.isScanning {
            return .scanning
        }
        if !engine.hasCompletedScan && engine.items.isEmpty {
            return .scanPending
        }
        if engine.items.isEmpty {
            return .emptyLibrary
        }
        if engine.pendingCount > 0 {
            return .readyToBackup(pending: engine.pendingCount)
        }
        return .completed(total: engine.items.count)
    }
}

func formatByteCount(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

extension Color {
    /// Pure OLED black in Dark Mode, clean Apple systemGroupedBackground in Light Mode.
    static let appBackground = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .systemGroupedBackground
    })

    static let appSubtleFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.06)
            : UIColor(white: 0.0, alpha: 0.05)
    })

    static let appSubtleStroke = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(white: 0.0, alpha: 0.08)
    })
}

func friendlyRouteLabel(for kind: DiscoveredPixel.RouteKind) -> String {
    switch kind {
    case .lan: return L10n.t("Wi-Fi local", "Local Wi-Fi")
    case .remote: return L10n.t("Red remota", "Remote network")
    case .relay: return L10n.t("Relay E2EE", "E2EE Relay")
    case .manual: return L10n.t("Ruta manual", "Manual route")
    }
}

struct StatusPill: View {
    let text: String
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.appSubtleFill, in: Capsule())
    }
}

struct DisabledHintLabel: View {
    let reason: String

    var body: some View {
        Label(reason, systemImage: "info.circle")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(reason)
    }
}

struct LabeledLiquidField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var keyboard: UIKeyboardType = .default
    var autocapitalization: TextInputAutocapitalization = .never

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .keyboardType(keyboard)
                .textInputAutocapitalization(autocapitalization)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    Color(uiColor: .tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous),
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.appSubtleStroke, lineWidth: 0.5),
                )
        }
    }
}

extension View {
    @ViewBuilder
    func liquidGlassCard(
        cornerRadius: CGFloat = 20,
        tint: Color? = nil,
        interactive: Bool = false,
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0.opacity(0.35)) } ?? Glass.regular
            let styled = interactive ? base.interactive() : base
            self.glassEffect(styled, in: shape)
        } else {
            self
                .background {
                    ZStack {
                        Color(uiColor: .secondarySystemGroupedBackground)
                        if let tint {
                            tint.opacity(0.55)
                        }
                    }
                    .clipShape(shape)
                }
                .overlay(
                    shape.stroke(Color.appSubtleStroke, lineWidth: 0.5),
                )
        }
    }

    @ViewBuilder
    func liquidGlassCircle(tint: Color? = nil) -> some View {
        if #available(iOS 26.0, *) {
            let base = tint.map { Glass.regular.tint($0.opacity(0.35)) } ?? Glass.regular
            self.glassEffect(base, in: Circle())
        } else {
            self.background(Color.appSubtleFill, in: Circle())
        }
    }

    @ViewBuilder
    func liquidGlassButtonStyle() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass)
        } else {
            self.buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    func liquidProminentButtonStyle() -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}
