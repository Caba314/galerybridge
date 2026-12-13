import Photos
import SwiftUI
import UIKit

struct HomeTabView: View {
    @ObservedObject var engine: SyncEngine
    let onOpenPairing: () -> Void
    let onSwitchTab: (PixelVaultTab) -> Void

    private var phase: LibraryBackupPhase {
        LibraryBackupPhase.resolve(engine: engine)
    }

    private var pendingPhotosCount: Int {
        engine.items.filter { !$0.isVideo && !$0.state.isCompletedOnPixel }.count
    }

    private var pendingVideosCount: Int {
        engine.items.filter { $0.isVideo && !$0.state.isCompletedOnPixel }.count
    }

    private var readyToVerifyPhotoCount: Int {
        Set(engine.awaitingGooglePhotosItems.map(\.photoLibraryAssetId)).count
    }

    private var connectivityBadge: (text: String, icon: String, tint: Color) {
        if let ep = engine.activeEndpoint {
            switch ep.routeKind {
            case .lan:
                return (L10n.t("Wi-Fi local", "Local Wi-Fi"), "wifi", .green)
            case .remote:
                return ("Tailscale", "network.badge.shield.half.filled", .cyan)
            case .relay:
                return (L10n.t("Relay E2EE", "E2EE Relay"), "lock.shield.fill", .cyan)
            case .manual:
                return (L10n.t("Conexión manual", "Manual connection"), "link", .cyan)
            }
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return (L10n.t("Esperando Wi-Fi", "Waiting for Wi-Fi"), "wifi.exclamationmark", .orange)
        }
        if !engine.discovery.discoveredPixels.isEmpty {
            return (L10n.t("Wi-Fi local disponible", "Local Wi-Fi available"), "wifi", .green)
        }
        if let creds = engine.credentials, creds.hasActiveRelayRoute {
            return (
                engine.isOnLocalInterface
                    ? L10n.t("Wi-Fi · Relay E2EE listo", "Wi-Fi · E2EE Relay ready")
                    : L10n.t("Datos · Relay E2EE listo", "Cellular · E2EE Relay ready"),
                "lock.shield",
                .cyan,
            )
        }
        if let creds = engine.credentials, !creds.remoteHost.isEmpty {
            return (
                engine.isOnLocalInterface
                    ? L10n.t("Wi-Fi · Red remota lista", "Wi-Fi · Remote network ready")
                    : L10n.t("Datos · Red remota lista", "Cellular · Remote network ready"),
                "network",
                .cyan,
            )
        }
        return (
            engine.isOnLocalInterface ? "Wi-Fi" : L10n.t("Datos móviles", "Cellular data"),
            engine.isOnLocalInterface ? "wifi" : "antenna.radiowaves.left.and.right",
            .secondary,
        )
    }

    private var connectionCheckDisabledReason: String? {
        if engine.credentials == nil {
            return L10n.t(
                "Vincula un dispositivo receptor primero para comprobar la conexión.",
                "Pair a receiver device first to check the connection.",
            )
        }
        if engine.isSyncing {
            return L10n.t(
                "Comprobación pausada mientras hay envíos en curso.",
                "Connection check paused while transfers are in progress.",
            )
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return L10n.t(
                "Estás en datos móviles y el respaldo celular está desactivado.",
                "You're on cellular data and cellular backup is disabled.",
            )
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    pixelConnectionCard

                    if engine.authorizationStatus != .authorized {
                        photoPermissionCard
                    }

                    backupOverviewCard

                    if engine.credentials != nil {
                        monthlyQuotaCard
                    }

                    if engine.failedCount > 0 || engine.lastError != nil {
                        errorNoticeBanner
                    }

                    if readyToVerifyPhotoCount > 0 && !engine.isSyncing {
                        verificationReadyBanner
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                if engine.authorizationStatus == .authorized || engine.authorizationStatus == .limited {
                    await engine.scanPhotoLibrary()
                }
                if engine.credentials != nil && !engine.isSyncing {
                    _ = await engine.checkPixelConnection()
                }
            }
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(L10n.t("Inicio", "Home"))
        }
    }

    // MARK: - 1. Pixel Connection & Target Storage

    @ViewBuilder
    private var pixelConnectionCard: some View {
        if let creds = engine.credentials {
            let route = connectivityBadge
            let pixelTitle = creds.pixelAlias?.isEmpty == false ? creds.pixelAlias! : L10n.t("Dispositivo receptor", "Receiver device")
            let isReachable = engine.activeEndpoint != nil || engine.isSyncing
            let dotColor: Color = isReachable ? .green : (engine.isCheckingConnection ? .blue : .secondary)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: engine.isSyncing ? "arrow.triangle.2.circlepath" : "iphone")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(isReachable ? .primary : .secondary)
                        .frame(width: 36, height: 36)
                        .background(Color.appSubtleFill, in: Circle())
                        .symbolEffect(.pulse, isActive: engine.isSyncing || engine.isCheckingConnection)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(pixelTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                        }

                        Text(compactConnectionMeta(route: route))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }

                    Spacer(minLength: 8)

                    if engine.isSyncing {
                        Text(L10n.t("Activo", "Active"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    } else {
                        Button {
                            Task { _ = await engine.checkPixelConnection() }
                        } label: {
                            if engine.isCheckingConnection {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 32, height: 32)
                        .background(Color.appSubtleFill, in: Circle())
                        .buttonStyle(.plain)
                        .disabled(engine.isCheckingConnection || connectionCheckDisabledReason != nil)
                        .accessibilityLabel(L10n.t("Comprobar conexión con el receptor", "Check receiver connection"))
                    }
                }

                if let reason = connectionCheckDisabledReason, !engine.isSyncing {
                    DisabledHintLabel(reason: reason)
                }
            }
            .padding(16)
            .liquidGlassCard(cornerRadius: 20)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Image(systemName: "link.badge.plus")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 38, height: 38)
                        .background(Color.appSubtleFill, in: Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("Sin dispositivo vinculado", "No paired device"))
                            .font(.subheadline.weight(.semibold))
                        Text(
                            engine.discovery.discoveredPixels.isEmpty
                                ? L10n.t("Vincula tu dispositivo receptor una sola vez para empezar.", "Pair your receiver device once to get started.")
                                : L10n.t(
                                    "\(engine.discovery.discoveredPixels.count) Receptor detectado en tu Wi-Fi.",
                                    "\(engine.discovery.discoveredPixels.count) receiver detected on your Wi-Fi.",
                                ),
                        )
                        .font(.caption)
                        .foregroundStyle(engine.discovery.discoveredPixels.isEmpty ? Color.secondary : Color.green)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                Button {
                    onOpenPairing()
                } label: {
                    Text(L10n.t("Vincular dispositivo receptor", "Pair receiver device"))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .liquidProminentButtonStyle()
                .tint(.blue)
            }
            .padding(16)
            .liquidGlassCard(cornerRadius: 20)
        }
    }

    private func compactConnectionMeta(route: (text: String, icon: String, tint: Color)) -> String {
        if engine.isCheckingConnection {
            return L10n.t("Comprobando conexión...", "Checking connection...")
        }
        if let free = engine.pixelFreeBytes {
            return L10n.t("\(route.text) · \(formatByteCount(free)) libres", "\(route.text) · \(formatByteCount(free)) free")
        }
        return route.text
    }

    private var connectionSubtitle: String {
        if engine.isCheckingConnection {
            return L10n.t("Verificando disponibilidad en Wi-Fi y Tailscale...", "Checking availability on Wi-Fi and Tailscale...")
        }
        if engine.isSyncing {
            if let ep = engine.activeEndpoint {
                return L10n.t(
                    "Conectado · Enviando vía \(friendlyRouteLabel(for: ep.routeKind))",
                    "Connected · Sending via \(friendlyRouteLabel(for: ep.routeKind))",
                )
            }
            return L10n.t("Sincronización en progreso...", "Sync in progress...")
        }
        if let ep = engine.activeEndpoint {
            return L10n.t(
                "Conectado · \(friendlyRouteLabel(for: ep.routeKind))",
                "Connected · \(friendlyRouteLabel(for: ep.routeKind))",
            )
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return L10n.t("En pausa fuera de Wi-Fi", "Paused outside Wi-Fi")
        }
        if !engine.discovery.discoveredPixels.isEmpty {
            return L10n.t("Disponible en tu red Wi-Fi", "Available on your Wi-Fi network")
        }
        return engine.lastError != nil
            ? L10n.t("Sin respuesta del receptor", "No response from receiver")
            : L10n.t("Toca Comprobar para verificar estado", "Tap Check to verify status")
    }

    // MARK: - 2. Photo Library Permission

    private var photoPermissionCard: some View {
        let auth = engine.authorizationStatus
        return VStack(alignment: .leading, spacing: 10) {
            Label(
                auth == .limited
                    ? L10n.t("Acceso limitado a la fototeca", "Limited photo library access")
                    : (auth == .denied || auth == .restricted
                        ? L10n.t("Permiso de Fotos denegado", "Photos permission denied")
                        : L10n.t("Acceso a la fototeca", "Photo library access")),
                systemImage: "photo.badge.checkmark",
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.orange)

            Text(
                auth == .limited
                    ? L10n.t(
                        "Solo algunas fotos están seleccionadas. Permite acceso total para respaldar toda tu fototeca.",
                        "Only selected photos are accessible. Allow full access to back up your entire library.",
                    )
                    : (auth == .denied || auth == .restricted
                        ? L10n.t(
                            "Activa el permiso de Fotos en Ajustes de iOS para poder escanear y respaldar.",
                            "Enable Photos permission in iOS Settings to scan and back up.",
                        )
                        : L10n.t(
                            "Autoriza el acceso a tus fotos y videos para detectar archivos pendientes.",
                            "Allow access to your photos and videos to detect pending files.",
                        )),
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if auth == .denied || auth == .restricted || auth == .limited {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label(
                        auth == .limited
                            ? L10n.t("Ampliar acceso a toda la fototeca", "Expand access to full library")
                            : L10n.t("Abrir Ajustes de iOS", "Open iOS Settings"),
                        systemImage: auth == .limited ? "photo.on.rectangle.angled" : "gear",
                    )
                    .frame(maxWidth: .infinity)
                }
                .liquidProminentButtonStyle()
                .tint(.orange)
            } else {
                Button {
                    Task { await engine.requestPhotoAuthorization() }
                } label: {
                    Label(L10n.t("Permitir acceso completo", "Allow full access"), systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                }
                .liquidProminentButtonStyle()
                .tint(.orange)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .liquidGlassCard(cornerRadius: 20)
    }

    // MARK: - 3. Backup Summary & Contextual Primary Action

    private var backupOverviewCard: some View {
        let cta = resolvePrimaryAction()

        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(phaseTitle)
                        .font(.title3.weight(.semibold))
                    Text(phaseSubtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: phaseIcon)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(phaseTint)
                    .symbolEffect(.pulse, isActive: engine.isSyncing || engine.isScanning)
            }

            if engine.isSyncing, let active = engine.currentTransferringItem {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(
                            engine.activeTransferringItems.count > 1
                                ? L10n.t(
                                    "Enviando \(active.filename) (+\(engine.activeTransferringItems.count - 1))",
                                    "Sending \(active.filename) (+\(engine.activeTransferringItems.count - 1))",
                                )
                                : L10n.t("Enviando \(active.filename)", "Sending \(active.filename)"),
                        )
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        Spacer()
                        Text(L10n.t("\(engine.pendingCount) rest.", "\(engine.pendingCount) left"))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if active.totalChunks > 0 {
                        ProgressView(
                            value: Double(active.uploadedChunks),
                            total: Double(active.totalChunks),
                        )
                        .tint(.blue)
                    } else {
                        ProgressView()
                    }
                }
            }

            HStack(spacing: 0) {
                compactCounter(
                    title: L10n.t("Pendientes", "Pending"),
                    value: engine.pendingCount,
                    subtitle: engine.pendingCount > 0
                        ? L10n.t("\(pendingPhotosCount)F · \(pendingVideosCount)V", "\(pendingPhotosCount)P · \(pendingVideosCount)V")
                        : L10n.t("Al día", "Up to date"),
                    tint: engine.pendingCount > 0 ? .primary : .secondary,
                )
                Divider().frame(height: 32).opacity(0.18)
                compactCounter(
                    title: L10n.t("Fotos", "Photos"),
                    value: engine.photoCount,
                    subtitle: L10n.t("Total", "Total"),
                    tint: .primary,
                )
                Divider().frame(height: 32).opacity(0.18)
                compactCounter(
                    title: L10n.t("Videos", "Videos"),
                    value: engine.videoCount,
                    subtitle: L10n.t("Total", "Total"),
                    tint: .primary,
                )
            }
            .padding(.vertical, 2)

            Divider().opacity(0.15)

            Button {
                onSwitchTab(.settings)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(engine.autoSyncEnabled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 7, height: 7)
                    Text(autoBackupSummaryText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint(L10n.t("Toca para ajustar el respaldo automático en Configuración", "Tap to adjust automatic backup in Settings"))

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button {
                        cta.action()
                    } label: {
                        HStack(spacing: 8) {
                            if cta.isLoading {
                                ProgressView()
                            } else {
                                Image(systemName: cta.icon)
                            }
                            Text(cta.title)
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .liquidProminentButtonStyle()
                    .tint(cta.tint)
                    .disabled(cta.disabledReason != nil || cta.isLoading)

                    if engine.credentials != nil &&
                        (engine.authorizationStatus == .authorized || engine.authorizationStatus == .limited) &&
                        !engine.isSyncing &&
                        engine.pendingCount > 0
                    {
                        Button {
                            Task { await engine.scanPhotoLibrary() }
                        } label: {
                            if engine.isScanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .liquidGlassButtonStyle()
                        .disabled(engine.isScanning)
                        .accessibilityLabel(L10n.t("Volver a escanear fototeca", "Rescan photo library"))
                    }
                }

                if let reason = cta.disabledReason {
                    DisabledHintLabel(reason: reason)
                }
            }
        }
        .padding(18)
        .liquidGlassCard(cornerRadius: 20)
    }

    private var autoBackupSummaryText: String {
        if !engine.autoSyncEnabled {
            return L10n.t("Respaldo automático desactivado (modo manual)", "Automatic backup off (manual mode)")
        }
        if engine.allowCellularSync {
            return L10n.t("Respaldo automático · Wi-Fi y datos", "Automatic backup · Wi-Fi & Cellular")
        }
        return L10n.t("Respaldo automático · Solo Wi-Fi", "Automatic backup · Wi-Fi only")
    }

    private func compactCounter(title: String, value: Int, subtitle: String, tint: Color) -> some View {
        VStack(spacing: 3) {
            Text("\(value)")
                .font(.title3.weight(.semibold).monospacedDigit())
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 4. Secondary Informational Banners

    private var errorNoticeBanner: some View {
        Button {
            onSwitchTab(.activity)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.red.opacity(0.9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        engine.failedCount > 0
                            ? L10n.t("\(engine.failedCount) elementos requieren reintento", "\(engine.failedCount) items need retry")
                            : L10n.t("Aviso de conexión", "Connection notice"),
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    if let err = engine.lastError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(15)
            .liquidGlassCard(cornerRadius: 18, interactive: true)
        }
        .buttonStyle(.plain)
    }

    private var verificationReadyBanner: some View {
        Button {
            onSwitchTab(.activity)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        L10n.t(
                            "\(readyToVerifyPhotoCount) listos para confirmar en tu galería",
                            "\(readyToVerifyPhotoCount) ready to confirm in your gallery",
                        ),
                    )
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    Text(
                        L10n.t(
                            "Verificados en tu dispositivo receptor. Revísalos antes de liberar espacio.",
                            "Verified on your receiver device. Review them before freeing up space.",
                        ),
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(15)
            .liquidGlassCard(cornerRadius: 18, interactive: true)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Phase Mapping (Principle 5, 6, 7)

    private var phaseTitle: String {
        switch phase {
        case .noPermission:
            return L10n.t("Permisos pendientes", "Permissions needed")
        case .scanning:
            return L10n.t("Escaneando fototeca...", "Scanning photo library...")
        case .scanPending:
            return L10n.t("Escaneo pendiente", "Scan pending")
        case .emptyLibrary:
            return L10n.t("Fototeca vacía", "Empty library")
        case .syncing:
            return L10n.t("Respaldo en curso", "Backup in progress")
        case .readyToBackup(let pending):
            return L10n.t("\(pending) pendientes por respaldar", "\(pending) pending to back up")
        case .completed:
            return L10n.t("Todo al día", "All caught up")
        }
    }

    private var phaseSubtitle: String {
        switch phase {
        case .noPermission(let status):
            if status == .denied || status == .restricted {
                return L10n.t(
                    "GaleryBridge no tiene permiso para leer tus fotos o videos.",
                    "GaleryBridge doesn't have permission to read your photos or videos.",
                )
            }
            return L10n.t(
                "Concede permiso de fototeca para detectar elementos nuevos.",
                "Grant photo library access to detect new items.",
            )
        case .scanning:
            return L10n.t(
                "Buscando fotografías y videos sin respaldar...",
                "Looking for unbacked-up photos and videos...",
            )
        case .scanPending:
            return L10n.t(
                "Analiza tu fototeca para detectar fotografías y videos por enviar.",
                "Scan your photo library to find photos and videos to send.",
            )
        case .emptyLibrary:
            return L10n.t(
                "No se encontraron fotografías ni videos en el iPhone.",
                "No photos or videos were found on this iPhone.",
            )
        case .syncing:
            return engine.statusMessage
        case .readyToBackup:
            return engine.statusMessage
        case .completed(let total):
            return L10n.t(
                "\(total) elementos respaldados y verificados en tu dispositivo receptor.",
                "\(total) items backed up and verified on your receiver device.",
            )
        }
    }

    private var phaseIcon: String {
        switch phase {
        case .noPermission: return "lock.shield"
        case .scanning: return "magnifyingglass"
        case .scanPending: return "photo.stack"
        case .emptyLibrary: return "photo.on.rectangle"
        case .syncing: return "arrow.up.circle.fill"
        case .readyToBackup: return "icloud.and.arrow.up"
        case .completed: return "checkmark.circle.fill"
        }
    }

    private var phaseTint: Color {
        switch phase {
        case .noPermission: return .orange
        case .scanning: return .blue
        case .scanPending: return .secondary
        case .emptyLibrary: return .secondary
        case .syncing: return .blue
        case .readyToBackup: return .primary
        case .completed: return .green
        }
    }

    private struct PrimaryCTA {
        let title: String
        let icon: String
        let tint: Color
        let isLoading: Bool
        let disabledReason: String?
        let action: () -> Void
    }

    private func resolvePrimaryAction() -> PrimaryCTA {
        let auth = engine.authorizationStatus
        if auth == .denied || auth == .restricted {
            return PrimaryCTA(
                title: L10n.t("Configurar permiso de Fotos", "Configure Photos permission"),
                icon: "gear",
                tint: .orange,
                isLoading: false,
                disabledReason: nil,
            ) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        }
        if auth != .authorized && auth != .limited {
            return PrimaryCTA(
                title: L10n.t("Permitir acceso a Fotos", "Allow Photos access"),
                icon: "photo.badge.checkmark",
                tint: .blue,
                isLoading: false,
                disabledReason: nil,
            ) {
                Task { await engine.requestPhotoAuthorization() }
            }
        }

        if engine.credentials == nil {
            return PrimaryCTA(
                title: L10n.t("Vincular receptor para respaldar", "Pair receiver to back up"),
                icon: "link.badge.plus",
                tint: .blue,
                isLoading: false,
                disabledReason: nil,
            ) {
                onOpenPairing()
            }
        }

        if engine.isSyncing {
            return PrimaryCTA(
                title: L10n.t("Pausar respaldo", "Pause backup"),
                icon: "pause.fill",
                tint: .orange,
                isLoading: false,
                disabledReason: nil,
            ) {
                engine.stopSync()
            }
        }

        if engine.isScanning {
            return PrimaryCTA(
                title: L10n.t("Escaneando fototeca...", "Scanning photo library..."),
                icon: "magnifyingglass",
                tint: .blue,
                isLoading: true,
                disabledReason: L10n.t("Espera a que finalice el análisis de la fototeca.", "Wait for the photo library scan to finish."),
            ) {}
        }

        if engine.pendingCount > 0 {
            let blockedByCellular = !engine.allowCellularSync && !engine.isOnLocalInterface
            return PrimaryCTA(
                title: L10n.t("Respaldar \(engine.pendingCount) pendientes", "Back up \(engine.pendingCount) pending"),
                icon: "arrow.up",
                tint: .blue,
                isLoading: false,
                disabledReason: blockedByCellular
                    ? L10n.t(
                        "Conectado por datos móviles con 'Solo Wi-Fi'. Activa datos móviles en Configuración o usa Wi-Fi.",
                        "On cellular data with 'Wi-Fi only'. Enable cellular data in Settings or connect to Wi-Fi.",
                    )
                    : nil,
            ) {
                engine.startAutoSyncIfIdle()
            }
        }

        return PrimaryCTA(
            title: L10n.t("Buscar nuevas fotos", "Scan for new photos"),
            icon: "arrow.clockwise",
            tint: .blue,
            isLoading: false,
            disabledReason: nil,
        ) {
            Task {
                await engine.scanPhotoLibrary()
                if engine.pendingCount > 0 && engine.autoSyncEnabled {
                    engine.startAutoSyncIfIdle()
                }
            }
        }
    }

    private var monthlyQuotaCard: some View {
        let isTailscale = engine.activeEndpoint?.routeKind == .remote
        let limit = max(1, engine.monthlyLimitBytes)
        let used = max(0, engine.monthlyUsedBytes)
        let ratio = min(1.0, Double(used) / Double(limit))
        let pct = Int((ratio * 100.0).rounded())
        let usedGb = String(format: "%.1f", Double(used) / (1024.0 * 1024.0 * 1024.0))
        let limitGb = String(format: "%.0f", Double(limit) / (1024.0 * 1024.0 * 1024.0))
        let tint: Color = isTailscale ? .green : (pct >= 90 ? .red : (pct >= 75 ? .orange : .cyan))

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(
                    L10n.t("Cuota mensual", "Monthly quota"),
                    systemImage: isTailscale ? "infinity.circle.fill" : "gauge.with.dots.needle.33percent",
                )
                .font(.subheadline.weight(.semibold))
                Spacer()
                Text(
                    isTailscale
                        ? L10n.t("Tailscale · Sin límite", "Tailscale · Unlimited")
                        : "\(usedGb) / \(limitGb) GB (\(pct)%)",
                )
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
            }

            if !isTailscale {
                ProgressView(value: ratio)
                    .tint(tint)
            }

            Text(
                isTailscale
                    ? L10n.t(
                        "Conectado por Tailscale: las transferencias directas no descuentan de tus \(limitGb) GB mensuales.",
                        "Connected via Tailscale: direct transfers do not count toward your \(limitGb) GB monthly cap.",
                    )
                    : L10n.t(
                        "Se reinicia el 1.º de cada mes. Conecta por Tailscale si necesitas expandir este límite.",
                        "Resets on the 1st of each month. Connect via Tailscale to expand this limit.",
                    ),
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if !isTailscale && pct >= 90 {
                Button {
                    onSwitchTab(.settings)
                } label: {
                    Label(
                        L10n.t("Expandir cuota con Tailscale", "Expand quota via Tailscale"),
                        systemImage: "network.badge.shield.half.filled",
                    )
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
