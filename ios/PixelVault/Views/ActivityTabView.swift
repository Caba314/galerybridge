import Photos
import SwiftUI

struct ActivityTabView: View {
    enum CategoryFilter: String, CaseIterable, Identifiable {
        case all = "Todos"
        case photos = "Fotos"
        case videos = "Videos"

        var id: String { rawValue }
    }

    enum StateFilter: String, CaseIterable, Identifiable {
        case all = "Todos"
        case pending = "Pendientes"
        case completed = "Respaldados"
        case failed = "Errores"

        var id: String { rawValue }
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
            return "Vincula tu dispositivo receptor primero."
        }
        if engine.isSyncing {
            return "Transferencia en curso."
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return "En espera de Wi-Fi."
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
            }
            .refreshable {
                await engine.scanPhotoLibrary()
            }
            .searchable(text: $searchText, prompt: "Buscar")
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Actividad")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !engine.items.isEmpty {
                        Menu {
                            Picker("Tipo", selection: $categoryFilter) {
                                ForEach(CategoryFilter.allCases) { cat in
                                    Text(cat.rawValue).tag(cat)
                                }
                            }
                        } label: {
                            Image(systemName: categoryFilter == .all
                                ? "line.3.horizontal.decrease.circle"
                                : "line.3.horizontal.decrease.circle.fill")
                        }
                        .accessibilityLabel("Filtrar por fotos o videos")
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
                        .accessibilityLabel(engine.isSyncing ? "Pausar respaldo" : "Actualizar actividad")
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
                Text("\(engine.pendingCount) \(engine.pendingCount == 1 ? "restante" : "restantes")")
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
            return "Respaldando · \(friendlyRouteLabel(for: ep.routeKind))"
        }
        return "Respaldando..."
    }

    // MARK: - Compact Errors Banner

    private var errorsBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red.opacity(0.9))

            VStack(alignment: .leading, spacing: 2) {
                Text(engine.failedCount > 0 ? "\(engine.failedCount) con error" : "Aviso de conexión")
                    .font(.subheadline.weight(.medium))
                if let error = engine.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            Button("Reintentar") {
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
                Text("\(uniqueAwaitingPhotoCount) \(uniqueAwaitingPhotoCount == 1 ? "archivo listo" : "archivos listos") en receptor")
                    .font(.subheadline.weight(.medium))
                Text("Ya puedes liberar espacio en este iPhone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button("Liberar") {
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
                    Text(filter.rawValue)
                        .font(.caption.weight(isSelected ? .semibold : .regular))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .foregroundStyle(isSelected ? Color.black : Color.secondary)
                        .background(
                            isSelected ? Color.white : Color.white.opacity(0.07),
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
                        Text("Ver más (\(filteredItems.count - displayLimit))")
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
                Text("Permiso de Fotos requerido")
                    .font(.subheadline.weight(.medium))
                Text("Autoriza el acceso en Inicio para ver tu actividad.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if engine.isScanning {
                ProgressView()
                Text("Buscando fotos y videos...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if engine.items.isEmpty {
                Image(systemName: "checkmark.circle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text(engine.hasCompletedScan ? "Todo al día" : "Sin actividad reciente")
                    .font(.subheadline.weight(.medium))
                Text(
                    engine.hasCompletedScan
                        ? "Tus fotos y videos nuevos aparecerán aquí."
                        : "Desliza hacia abajo para actualizar.",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

                if engine.credentials == nil {
                    Button("Vincular receptor") {
                        onOpenPairing()
                    }
                    .font(.caption.weight(.semibold))
                    .liquidGlassButtonStyle()
                    .padding(.top, 4)
                }
            } else {
                Text("Sin elementos en «\(stateFilter.rawValue)»")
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
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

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
                Button("Reintentar") {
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
            let kind = item.isVideo ? "Video" : "Foto"
            return ext.isEmpty ? kind : "\(kind) \(ext)"
        }
        return trimmed
    }

    private func shortStateLabel(for item: InventoryItem) -> String {
        switch item.state {
        case .transferring:
            return "Enviando"
        case .discovered, .queued:
            return "En cola"
        case .received, .hashVerified, .visibleInMediaStore, .awaitingGooglePhotos, .cloudVerified:
            return "Respaldado"
        case .failed:
            return "Error"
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
