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
                return ("Wi-Fi local", "wifi", .green)
            case .remote:
                return ("Tailscale", "network.badge.shield.half.filled", .cyan)
            case .relay:
                return ("Relay E2EE", "lock.shield.fill", .cyan)
            case .manual:
                return ("Conexión manual", "link", .cyan)
            }
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return ("Esperando Wi-Fi", "wifi.exclamationmark", .orange)
        }
        if !engine.discovery.discoveredPixels.isEmpty {
            return ("Wi-Fi local disponible", "wifi", .green)
        }
        if let creds = engine.credentials, let relay = creds.relayBaseUrl, !relay.isEmpty {
            return (engine.isOnLocalInterface ? "Wi-Fi · Relay E2EE listo" : "Datos · Relay E2EE listo", "lock.shield", .cyan)
        }
        if let creds = engine.credentials, !creds.remoteHost.isEmpty {
            return (engine.isOnLocalInterface ? "Wi-Fi · Red remota lista" : "Datos · Red remota lista", "network", .cyan)
        }
        return (engine.isOnLocalInterface ? "Wi-Fi" : "Datos móviles", engine.isOnLocalInterface ? "wifi" : "antenna.radiowaves.left.and.right", .secondary)
    }

    private var connectionCheckDisabledReason: String? {
        if engine.credentials == nil {
            return "Vincula un dispositivo receptor primero para comprobar la conexión."
        }
        if engine.isSyncing {
            return "Comprobación pausada mientras hay envíos en curso."
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return "Estás en datos móviles y el respaldo celular está desactivado."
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

                    if engine.failedCount > 0 || engine.lastError != nil {
                        errorNoticeBanner
                    }

                    if readyToVerifyPhotoCount > 0 && !engine.isSyncing {
                        verificationReadyBanner
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .refreshable {
                if engine.authorizationStatus == .authorized || engine.authorizationStatus == .limited {
                    await engine.scanPhotoLibrary()
                }
                if engine.credentials != nil && !engine.isSyncing {
                    _ = await engine.checkPixelConnection()
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Inicio")
        }
    }

    // MARK: - 1. Pixel Connection & Target Storage

    @ViewBuilder
    private var pixelConnectionCard: some View {
        if let creds = engine.credentials {
            let route = connectivityBadge
            let pixelTitle = creds.pixelAlias?.isEmpty == false ? creds.pixelAlias! : "Dispositivo Pixel"
            let isReachable = engine.activeEndpoint != nil || engine.isSyncing
            let dotColor: Color = isReachable ? .green : (engine.isCheckingConnection ? .blue : .secondary)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: engine.isSyncing ? "arrow.triangle.2.circlepath" : "iphone")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(isReachable ? .primary : .secondary)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.06), in: Circle())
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
                        Text("Activo")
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
                        .background(Color.white.opacity(0.06), in: Circle())
                        .buttonStyle(.plain)
                        .disabled(engine.isCheckingConnection || connectionCheckDisabledReason != nil)
                        .accessibilityLabel("Comprobar conexión con el receptor")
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
                        .background(Color.white.opacity(0.06), in: Circle())

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sin dispositivo vinculado")
                            .font(.subheadline.weight(.semibold))
                        Text(
                            engine.discovery.discoveredPixels.isEmpty
                                ? "Vincula tu dispositivo receptor una sola vez para empezar."
                                : "\(engine.discovery.discoveredPixels.count) Receptor detectado en tu Wi-Fi.",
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
                    Text("Vincular dispositivo Pixel")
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
            return "Comprobando conexión..."
        }
        if let free = engine.pixelFreeBytes {
            return "\(route.text) · \(formatByteCount(free)) libres"
        }
        return route.text
    }

    private var connectionSubtitle: String {
        if engine.isCheckingConnection {
            return "Verificando disponibilidad en Wi-Fi y Tailscale..."
        }
        if engine.isSyncing {
            if let ep = engine.activeEndpoint {
                return "Conectado · Enviando vía \(friendlyRouteLabel(for: ep.routeKind))"
            }
            return "Sincronización en progreso..."
        }
        if let ep = engine.activeEndpoint {
            return "Conectado · \(friendlyRouteLabel(for: ep.routeKind))"
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return "En pausa fuera de Wi-Fi"
        }
        if !engine.discovery.discoveredPixels.isEmpty {
            return "Disponible en tu red Wi-Fi"
        }
        return engine.lastError != nil ? "Sin respuesta del receptor" : "Toca Comprobar para verificar estado"
    }

    // MARK: - 2. Photo Library Permission

    private var photoPermissionCard: some View {
        let auth = engine.authorizationStatus
        return VStack(alignment: .leading, spacing: 10) {
            Label(
                auth == .limited
                    ? "Acceso limitado a la fototeca"
                    : (auth == .denied || auth == .restricted ? "Permiso de Fotos denegado" : "Acceso a la fototeca"),
                systemImage: "photo.badge.checkmark",
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.orange)

            Text(
                auth == .limited
                    ? "Solo algunas fotos están seleccionadas. Permite acceso total para respaldar toda tu fototeca."
                    : (auth == .denied || auth == .restricted
                        ? "Activa el permiso de Fotos en Ajustes de iOS para poder escanear y respaldar."
                        : "Autoriza el acceso a tus fotos y videos para detectar archivos pendientes."),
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
                        auth == .limited ? "Ampliar acceso a toda la fototeca" : "Abrir Ajustes de iOS",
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
                    Label("Permitir acceso completo", systemImage: "photo.on.rectangle.angled")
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
                                ? "Enviando \(active.filename) (+\(engine.activeTransferringItems.count - 1))"
                                : "Enviando \(active.filename)",
                        )
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        Spacer()
                        Text("\(engine.pendingCount) rest.")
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
                    title: "Pendientes",
                    value: engine.pendingCount,
                    subtitle: engine.pendingCount > 0 ? "\(pendingPhotosCount)F · \(pendingVideosCount)V" : "Al día",
                    tint: engine.pendingCount > 0 ? .primary : .secondary,
                )
                Divider().frame(height: 32).opacity(0.18)
                compactCounter(
                    title: "Fotos",
                    value: engine.photoCount,
                    subtitle: "Total",
                    tint: .primary,
                )
                Divider().frame(height: 32).opacity(0.18)
                compactCounter(
                    title: "Videos",
                    value: engine.videoCount,
                    subtitle: "Total",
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
            .accessibilityHint("Toca para ajustar el respaldo automático en Configuración")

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
                        .accessibilityLabel("Volver a escanear fototeca")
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
            return "Respaldo automático desactivado (modo manual)"
        }
        if engine.allowCellularSync {
            return "Respaldo automático · Wi-Fi y datos"
        }
        return "Respaldo automático · Solo Wi-Fi"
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
                            ? "\(engine.failedCount) elementos requieren reintento"
                            : "Aviso de conexión",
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
                    Text("\(readyToVerifyPhotoCount) listos para confirmar en tu galería")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("Verificados en tu dispositivo receptor. Revísalos antes de liberar espacio.")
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
            return "Permisos pendientes"
        case .scanning:
            return "Escaneando fototeca..."
        case .scanPending:
            return "Escaneo pendiente"
        case .emptyLibrary:
            return "Fototeca vacía"
        case .syncing:
            return "Respaldo en curso"
        case .readyToBackup(let pending):
            return "\(pending) pendientes por respaldar"
        case .completed:
            return "Todo al día"
        }
    }

    private var phaseSubtitle: String {
        switch phase {
        case .noPermission(let status):
            if status == .denied || status == .restricted {
                return "PixelVault no tiene permiso para leer tus fotos o videos."
            }
            return "Concede permiso de fototeca para detectar elementos nuevos."
        case .scanning:
            return "Buscando fotografías y videos sin respaldar..."
        case .scanPending:
            return "Analiza tu fototeca para detectar fotografías y videos por enviar."
        case .emptyLibrary:
            return "No se encontraron fotografías ni videos en el iPhone."
        case .syncing:
            return engine.statusMessage
        case .readyToBackup:
            return engine.statusMessage
        case .completed(let total):
            return "\(total) elementos respaldados y verificados en tu dispositivo receptor."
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
                title: "Configurar permiso de Fotos",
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
                title: "Permitir acceso a Fotos",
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
                title: "Vincular receptor para respaldar",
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
                title: "Pausar respaldo",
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
                title: "Escaneando fototeca...",
                icon: "magnifyingglass",
                tint: .blue,
                isLoading: true,
                disabledReason: "Espera a que finalice el análisis de la fototeca.",
            ) {}
        }

        if engine.pendingCount > 0 {
            let blockedByCellular = !engine.allowCellularSync && !engine.isOnLocalInterface
            return PrimaryCTA(
                title: "Respaldar \(engine.pendingCount) pendientes",
                icon: "arrow.up",
                tint: .blue,
                isLoading: false,
                disabledReason: blockedByCellular
                    ? "Conectado por datos móviles con 'Solo Wi-Fi'. Activa datos móviles en Configuración o usa Wi-Fi."
                    : nil,
            ) {
                engine.startAutoSyncIfIdle()
            }
        }

        return PrimaryCTA(
            title: "Buscar nuevas fotos",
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
}
