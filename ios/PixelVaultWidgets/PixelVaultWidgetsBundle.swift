import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct PixelVaultWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PixelVaultQuickBackupWidget()
        PixelVaultSyncLiveActivity()
    }
}

struct PixelVaultWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSyncSnapshot
}

struct PixelVaultWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> PixelVaultWidgetEntry {
        PixelVaultWidgetEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (PixelVaultWidgetEntry) -> Void) {
        let snap = WidgetSnapshotStore.load() ?? .placeholder
        completion(PixelVaultWidgetEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PixelVaultWidgetEntry>) -> Void) {
        let snap = WidgetSnapshotStore.load() ?? WidgetSyncSnapshot(
            pendingCount: 0,
            completedCount: 0,
            lastFilename: nil,
            isSyncing: false,
            statusText: L10n.t("Toca para respaldar tu galería", "Tap to back up your gallery")
        )
        let entry = PixelVaultWidgetEntry(date: Date(), snapshot: snap)
        let refreshDate = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(refreshDate)))
    }
}

struct PixelVaultQuickBackupWidget: Widget {
    let kind = "PixelVaultQuickBackupWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PixelVaultWidgetProvider()) { entry in
            PixelVaultQuickBackupWidgetView(entry: entry)
                .widgetURL(URL(string: "galerybridge://sync"))
                .containerBackground(for: .widget) {
                    ZStack {
                        Color.black
                        RadialGradient(
                            colors: [
                                Color.cyan.opacity(0.22),
                                Color.blue.opacity(0.14),
                                Color.clear,
                            ],
                            center: .topTrailing,
                            startRadius: 10,
                            endRadius: 210
                        )
                    }
                }
        }
        .configurationDisplayName(L10n.t("Respaldar galería", "Back up gallery"))
        .description(
            L10n.t(
                "Inicia la copia hacia tu dispositivo receptor y abre la Live Activity con los archivos que se están subiendo.",
                "Starts backup to your receiver device and opens a Live Activity with the files being uploaded."
            )
        )
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular])
    }
}

private struct PixelVaultQuickBackupWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: PixelVaultWidgetEntry

    private var isAccentedGlass: Bool {
        renderingMode != .fullColor
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 2) {
                    Image(systemName: entry.snapshot.isSyncing ? "arrow.triangle.2.circlepath" : "icloud.and.arrow.up.fill")
                        .font(.system(size: 16, weight: .semibold))
                    Text("\(entry.snapshot.pendingCount)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                }
            }
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("Respaldar galería", "Back up gallery"))
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                    Text(
                        entry.snapshot.pendingCount > 0
                            ? L10n.t(
                                "\(entry.snapshot.pendingCount) pendientes • \(entry.snapshot.completedCount) listos",
                                "\(entry.snapshot.pendingCount) pending • \(entry.snapshot.completedCount) done"
                            )
                            : L10n.t(
                                "\(entry.snapshot.completedCount) sincronizados",
                                "\(entry.snapshot.completedCount) synced"
                            )
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        case .systemSmall:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "photo.stack.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.cyan))
                    Text("GaleryBridge")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white.opacity(0.9)))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }

                Spacer(minLength: 2)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        entry.snapshot.pendingCount > 0
                            ? L10n.t("\(entry.snapshot.pendingCount) pendientes", "\(entry.snapshot.pendingCount) pending")
                            : L10n.t("Al día", "Up to date")
                    )
                    .font(.headline.weight(.bold))
                    .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                    .lineLimit(1)
                    Text(
                        entry.snapshot.lastFilename
                            ?? L10n.t("\(entry.snapshot.completedCount) en receptor", "\(entry.snapshot.completedCount) on receiver")
                    )
                    .font(.caption2)
                    .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white.opacity(0.7)))
                    .lineLimit(1)
                }

                sendButton(compact: true)
            }
            .padding(2)
        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "photo.stack.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.cyan))
                        Text("GaleryBridge")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 6) {
                        statPill(label: L10n.t("Pend.", "Pend."), value: "\(entry.snapshot.pendingCount)", tint: .cyan)
                        statPill(label: L10n.t("Listos", "Done"), value: "\(entry.snapshot.completedCount)", tint: .green)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.snapshot.statusText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                        .lineLimit(2)
                        .minimumScaleFactor(0.9)

                    if let last = entry.snapshot.lastFilename {
                        Text(L10n.t("Último: \(last)", "Latest: \(last)"))
                            .font(.caption2)
                            .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white.opacity(0.68)))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)

                sendButton(compact: false)
            }
            .padding(2)
        }
    }

    @ViewBuilder
    private func sendButton(compact: Bool) -> some View {
        let labelContent = HStack(spacing: 7) {
            Image(systemName: entry.snapshot.isSyncing ? "arrow.up.circle.fill" : "paperplane.fill")
                .font(.system(size: compact ? 12 : 13, weight: .bold))
            Text(compact ? L10n.t("Respaldar", "Back up") : L10n.t("Respaldar galería", "Back up gallery"))
                .font(.system(size: compact ? 12 : 13, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 8 : 9)
        .frame(maxWidth: .infinity)
        .background {
            if isAccentedGlass {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1.2)
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.cyan.opacity(0.88), Color.blue.opacity(0.92)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.9)
                    )
            }
        }

        if entry.snapshot.isProPlanActive && entry.snapshot.isPaired {
            Button(intent: SilentBackgroundBackupIntent()) {
                labelContent
            }
            .buttonStyle(.plain)
        } else {
            Button(intent: SendToGooglePhotosIntent()) {
                labelContent
            }
            .buttonStyle(.plain)
        }
    }

    private func statPill(label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
                .frame(width: 5, height: 5)
            Text("\(value) \(label)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isAccentedGlass ? AnyShapeStyle(.primary) : AnyShapeStyle(.white.opacity(0.9)))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            if isAccentedGlass {
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.32), lineWidth: 0.9)
            } else {
                Capsule()
                    .fill(Color.white.opacity(0.1))
            }
        }
    }
}

struct PixelVaultSyncLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PixelVaultSyncAttributes.self) { context in
            lockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.28))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let isStale = context.isStale
            let accent = accentColor(for: state, isStale: isStale)
            let symbol = statusSymbol(for: state, isStale: isStale)
            let pct = Int((min(max(state.overallProgress, 0), 1) * 100).rounded())

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: symbol)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(accent)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(progressCounter(state))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("GaleryBridge")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("· \(shortStatusTitle(for: state, isStale: isStale))")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.7))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text("\(pct)%")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                        }

                        if let errorMessage = state.errorMessage {
                            Text(errorMessage)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }

                        ProgressView(value: min(max(state.overallProgress, 0), 1))
                            .tint(accent)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                }
            } compactLeading: {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
            } compactTrailing: {
                Text(state.totalFiles >= 100 ? "\(pct)%" : progressCounter(state))
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } minimal: {
                if !state.isFinished && !isStale && state.totalFiles > 0 {
                    Text("\(pct)%")
                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                } else {
                    Image(systemName: symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(accent)
                }
            }
            .widgetURL(URL(string: "galerybridge://sync"))
            .keylineTint(accent)
        }
    }

    @ViewBuilder
    private func lockScreenView(context: ActivityViewContext<PixelVaultSyncAttributes>) -> some View {
        let state = context.state
        let isStale = context.isStale
        let accent = accentColor(for: state, isStale: isStale)
        let progress = min(max(state.overallProgress, 0), 1)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: statusSymbol(for: state, isStale: isStale))
                    .font(.title3.weight(.medium))
                    .foregroundStyle(accent)

                VStack(alignment: .leading, spacing: 1) {
                    Text(shortStatusTitle(for: state, isStale: isStale))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(shortRouteLabel(state.routeLabel))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(progressCounter(state))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }

            if let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            ProgressView(value: progress)
                .tint(accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func isGenuineCompletion(_ state: PixelVaultSyncAttributes.ContentState) -> Bool {
        guard state.isFinished, state.errorMessage == nil, state.overallProgress >= 0.999 else {
            return false
        }
        let lower = state.statusTitle.lowercased()
        let nonCompletionKeywords = ["paus", "espera", "sin ", "desvinc", "permiso", "wait", "unpair", "error", "cancel", "requerido"]
        return !nonCompletionKeywords.contains(where: { lower.contains($0) })
    }

    private func statusSymbol(for state: PixelVaultSyncAttributes.ContentState, isStale: Bool) -> String {
        if state.errorMessage != nil { return "exclamationmark.triangle.fill" }
        if isGenuineCompletion(state) { return "checkmark.circle.fill" }
        if isStale || state.isFinished { return "pause.circle.fill" }
        return "arrow.up.circle.fill"
    }

    private func accentColor(for state: PixelVaultSyncAttributes.ContentState, isStale: Bool) -> Color {
        if state.errorMessage != nil { return .orange }
        if isGenuineCompletion(state) { return .green }
        if isStale || state.isFinished { return .orange }
        return .white
    }

    private func shortStatusTitle(for state: PixelVaultSyncAttributes.ContentState, isStale: Bool) -> String {
        if state.errorMessage != nil { return state.statusTitle }
        if isGenuineCompletion(state) { return L10n.t("Respaldo completado", "Backup complete") }
        if isStale { return L10n.t("En pausa", "Paused") }
        if state.isFinished {
            return state.statusTitle.isEmpty ? L10n.t("En pausa", "Paused") : state.statusTitle
        }
        return L10n.t("Respaldando", "Backing up")
    }

    private func shortRouteLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("relay") { return L10n.t("Relay E2EE", "E2EE Relay") }
        if lower.contains("tailscale") || lower.contains("remoto") || lower.contains("remote") { return "Tailscale" }
        if lower.contains("lan") || lower.contains("wi-fi") || lower.contains("bonjour") { return L10n.t("Wi-Fi local", "Local Wi-Fi") }
        return raw
    }

    private func progressCounter(_ state: PixelVaultSyncAttributes.ContentState) -> String {
        guard state.totalFiles > 0 else { return "0/0" }
        return "\(min(state.completedFiles, state.totalFiles))/\(state.totalFiles)"
    }
}
