import Photos
import SwiftUI

struct ActivityTabView: View {
    enum CategoryFilter: String, CaseIterable, Identifiable {
        case all = "Todos"
        case photos = "Fotos"
        case videos = "Videos"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return L10n.t("Todos", "All")
            case .photos: return L10n.t("Fotos", "Photos")
            case .videos: return L10n.t("Videos", "Videos")
            }
        }
    }

    enum StateFilter: String, CaseIterable, Identifiable {
        case all = "Todos"
        case pending = "Pendientes"
        case completed = "Respaldados"
        case failed = "Errores"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return L10n.t("Todos", "All")
            case .pending: return L10n.t("Pendientes", "Pending")
            case .completed: return L10n.t("Respaldados", "Backed up")
            case .failed: return L10n.t("Errores", "Errors")
            }
        }
    }

    @ObservedObject var engine: SyncEngine
    let onRequestManualDelete: () -> Void
    let onOpenPairing: () -> Void

    @State private var categoryFilter: CategoryFilter = .all
    @State private var stateFilter: StateFilter = .all
    @State private var searchText: String = ""
    @State private var displayLimit: Int = 100

    private var categoryFilteredItems: [InventoryItem] {
        engine.items.filter { item in
            switch categoryFilter {
            case .all: return true
            case .photos: return !item.isVideo
            case .videos: return item.isVideo
            }
        }
    }

    private var filteredItems: [InventoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return categoryFilteredItems.filter { item in
            let matchesState: Bool = {
                switch stateFilter {
                case .all:
                    return true
                case .pending:
                    return !item.state.isCompletedOnPixel
                case .failed:
                    return item.state == .failed
                case .completed:
                    return item.state.isCompletedOnPixel
                }
            }()
            guard matchesState else { return false }
            if query.isEmpty { return true }
            return item.filename.lowercased().contains(query)
                || friendlyDisplayName(for: item).lowercased().contains(query)
                || (item.targetFolder?.lowercased().contains(query) ?? false)
        }
    }

    private var visibleItems: ArraySlice<InventoryItem> {
        filteredItems.prefix(displayLimit)
    }

    private var visibleStateFilters: [StateFilter] {
        if engine.failedCount > 0 || stateFilter == .failed {
            return [.all, .pending, .completed, .failed]
        }
        return [.all, .pending, .completed]
    }

    private var retryDisabledReason: String? {
        if engine.credentials == nil {
            return L10n.t("Vincula tu dispositivo receptor primero.", "Pair your receiver device first.")
        }
        if engine.isSyncing {
            return L10n.t("Transferencia en curso.", "Transfer in progress.")
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return L10n.t("En espera de Wi-Fi.", "Waiting for Wi-Fi.")
        }
        return nil
    }

    private var uniqueAwaitingPhotoCount: Int {
        Set(engine.awaitingGooglePhotosItems.map(\.photoLibraryAssetId)).count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if engine.isSyncing {
                        liveStatusStrip
                    }

                    if engine.failedCount > 0 || engine.lastError != nil {
                        errorsBanner
                    }

                    if engine.credentials != nil && uniqueAwaitingPhotoCount > 0 {
                        freeSpaceBanner
                    }

                    if !engine.items.isEmpty {
                        filterBar
                    }

                    historyListSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .refreshable {
                await engine.scanPhotoLibrary()
            }
            .searchable(text: $searchText, prompt: L10n.t("Buscar", "Search"))
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(L10n.t("Actividad", "Activity"))
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !engine.items.isEmpty {
                        Menu {
                            Picker(L10n.t("Tipo", "Type"), selection: $categoryFilter) {
                                ForEach(CategoryFilter.allCases) { cat in
                                    Text(cat.title).tag(cat)
                                }
                            }
                        } label: {
                            Image(systemName: categoryFilter == .all
                                ? "line.3.horizontal.decrease.circle"
                                : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel(L10n.t("Filtrar por fotos o videos", "Filter by photos or videos"))
                    }

                    if engine.isScanning {
                        ProgressView()
                    } else if engine.credentials != nil {
                        Button {
                            if engine.isSyncing {
                                engine.stopSync()
                            } else {
                                Task {
                                    await engine.scanPhotoLibrary()
                                    if engine.autoSyncEnabled && engine.pendingCount > 0 {
                                        engine.startAutoSyncIfIdle()
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: engine.isSyncing ? "pause.fill" : "arrow.clockwise")
                        }
                        .accessibilityLabel(
                            engine.isSyncing
                                ? L10n.t("Pausar respaldo", "Pause backup")
                                : L10n.t("Actualizar actividad", "Refresh activity"),
                        )
                    }
                }
            }
            .onChange(of: categoryFilter) { _, _ in
                displayLimit = 100
            }
            .onChange(of: stateFilter) { _, _ in
                displayLimit = 100
            }
        }
    }

    // MARK: - Minimal Live Status Strip

    private var liveStatusStrip: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.blue)
                .frame(width: 7, height: 7)

            Text(liveRouteSummary)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if engine.pendingCount > 0 {
                Text(
                    L10n.t(
                        "\(engine.pendingCount) \(engine.pendingCount == 1 ? "restante" : "restantes")",
                        "\(engine.pendingCount) remaining",
                    ),
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassCard(cornerRadius: 14)
    }

    private var liveRouteSummary: String {
        if let ep = engine.activeEndpoint {
            return L10n.t(
                "Respaldando · \(friendlyRouteLabel(for: ep.routeKind))",
                "Backing up · \(friendlyRouteLabel(for: ep.routeKind))",
            )
        }
        return L10n.t("Respaldando...", "Backing up...")
    }

    // MARK: - Compact Errors Banner

    private var errorsBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red.opacity(0.9))

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    engine.failedCount > 0
                        ? L10n.t("\(engine.failedCount) con error", "\(engine.failedCount) failed")
                        : L10n.t("Aviso de conexión", "Connection notice"),
                )
                .font(.subheadline.weight(.medium))
                if let error = engine.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            Button(L10n.t("Reintentar", "Retry")) {
                Task { await engine.retryFailedItems() }
            }
            .font(.caption.weight(.semibold))
            .liquidGlassButtonStyle()
            .disabled(retryDisabledReason != nil)
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 16)
    }

    // MARK: - Compact Free Space Banner (only visible when files are ready)

    private var freeSpaceBanner: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    L10n.t(
                        "\(uniqueAwaitingPhotoCount) \(uniqueAwaitingPhotoCount == 1 ? "archivo listo" : "archivos listos") en receptor",
                        "\(uniqueAwaitingPhotoCount) \(uniqueAwaitingPhotoCount == 1 ? "file ready" : "files ready") on receiver",
                    ),
                )
                .font(.subheadline.weight(.medium))
                Text(L10n.t("Ya puedes liberar espacio en este iPhone", "You can now free up space on this iPhone"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(L10n.t("Liberar", "Free up")) {
                onRequestManualDelete()
            }
            .font(.caption.weight(.semibold))
            .tint(.red)
            .liquidGlassButtonStyle()
        }
        .padding(14)
        .liquidGlassCard(cornerRadius: 16)
    }

    // MARK: - Single Clean Filter Bar

    private var filterBar: some View {
        HStack(spacing: 8) {
            ForEach(visibleStateFilters) { filter in
                let isSelected = stateFilter == filter
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        stateFilter = filter
                    }
                } label: {
                    Text(filter.title)
                        .font(.caption.weight(isSelected ? .semibold : .regular))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : Color.secondary)
                        .background(
                            isSelected ? Color.primary : Color.appSubtleFill,
                            in: Capsule(),
                        )
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - History List

    @ViewBuilder
    private var historyListSection: some View {
        if filteredItems.isEmpty {
            emptyHistoryCard
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                    historyRow(item)
                    if index < visibleItems.count - 1 {
                        Divider().opacity(0.12).padding(.leading, 42)
                    }
                }

                if filteredItems.count > displayLimit {
                    Divider().opacity(0.12)
                    Button {
                        displayLimit += 100
                    } label: {
                        Text(
                            L10n.t(
                                "Ver más (\(filteredItems.count - displayLimit))",
                                "Show more (\(filteredItems.count - displayLimit))",
                            ),
                        )
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.blue)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .liquidGlassCard(cornerRadius: 18)
        }
    }

    private var emptyHistoryCard: some View {
        VStack(spacing: 8) {
            if engine.authorizationStatus != .authorized && engine.authorizationStatus != .limited {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(L10n.t("Permiso de Fotos requerido", "Photos permission required"))
                    .font(.subheadline.weight(.medium))
                Text(L10n.t("Autoriza el acceso en Inicio para ver tu actividad.", "Allow access in Home to view your activity."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if engine.isScanning {
                ProgressView()
                Text(L10n.t("Buscando fotos y videos...", "Scanning for photos and videos..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if engine.items.isEmpty {
                Image(systemName: "checkmark.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(
                    engine.hasCompletedScan
                        ? L10n.t("Todo al día", "All caught up")
                        : L10n.t("Sin actividad reciente", "No recent activity"),
                )
                .font(.subheadline.weight(.medium))
                Text(
                    engine.hasCompletedScan
                        ? L10n.t("Tus fotos y videos nuevos aparecerán aquí.", "Your new photos and videos will appear here.")
                        : L10n.t("Desliza hacia abajo para actualizar.", "Pull down to refresh."),
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

                if engine.credentials == nil {
                    Button(L10n.t("Vincular receptor", "Pair receiver")) {
                        onOpenPairing()
                    }
                    .font(.caption.weight(.semibold))
                    .liquidGlassButtonStyle()
                    .padding(.top, 4)
                }
            } else {
                Text(L10n.t("Sin elementos en «\(stateFilter.title)»", "No items in \"\(stateFilter.title)\""))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 32)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 18)
    }

    private func historyRow(_ item: InventoryItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: item.isLivePhotoVideo ? "livephoto" : (item.isVideo ? "video" : "photo"))
                .font(.subheadline)
                .foregroundStyle(iconColor(for: item))
                .frame(width: 26, height: 26)
                .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(friendlyDisplayName(for: item))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text(shortStateLabel(for: item))
                        .foregroundStyle(statusTextColor(for: item))
                    if item.byteCount > 0 {
                        Text("·")
                        Text(formatByteCount(item.byteCount))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if item.state == .transferring && item.totalChunks > 1 {
                    ProgressView(
                        value: Double(item.uploadedChunks),
                        total: Double(item.totalChunks),
                    )
                    .tint(.blue)
                    .padding(.top, 2)
                }

                if item.state == .failed, let err = item.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red.opacity(0.9))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if item.state == .failed {
                Button(L10n.t("Reintentar", "Retry")) {
                    Task { await engine.retryFailedItems(assetId: item.assetId) }
                }
                .font(.caption2.weight(.semibold))
                .liquidGlassButtonStyle()
                .disabled(retryDisabledReason != nil)
            } else if item.state.isCompletedOnPixel {
                Image(systemName: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else if item.state == .transferring {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "clock")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 10)
    }

    private func friendlyDisplayName(for item: InventoryItem) -> String {
        let trimmed = item.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (trimmed as NSString).pathExtension.uppercased()
        let stem = (trimmed as NSString).deletingPathExtension
        let isUuidLike = stem.count >= 32
            && stem.allSatisfy { $0.isHexDigit || $0 == "-" }
        if isUuidLike || trimmed.isEmpty {
            if item.isLivePhotoVideo { return "Live Photo" }
            let kind = item.isVideo ? L10n.t("Video", "Video") : L10n.t("Foto", "Photo")
            return ext.isEmpty ? kind : "\(kind) \(ext)"
        }
        return trimmed
    }

    private func shortStateLabel(for item: InventoryItem) -> String {
        switch item.state {
        case .transferring:
            return L10n.t("Enviando", "Sending")
        case .discovered, .queued:
            return L10n.t("En cola", "Queued")
        case .received, .hashVerified, .visibleInMediaStore, .awaitingGooglePhotos, .cloudVerified:
            return L10n.t("Respaldado", "Backed up")
        case .failed:
            return L10n.t("Error", "Failed")
        }
    }

    private func iconColor(for item: InventoryItem) -> Color {
        if item.state == .failed { return .red.opacity(0.9) }
        if item.state == .transferring { return .blue }
        if item.state.isCompletedOnPixel { return .green.opacity(0.85) }
        return .secondary
    }

    private func statusTextColor(for item: InventoryItem) -> Color {
        if item.state == .failed { return .red.opacity(0.9) }
        if item.state.isCompletedOnPixel { return .green }
        if item.state == .transferring { return .blue }
        return .secondary
    }
}
