import Foundation

actor TransferInventoryStore {
    private let fileURL: URL
    private var itemsByAssetId: [String: InventoryItem] = [:]
    private var dirtyCount = 0
    private var pendingPersistTask: Task<Void, Never>?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("GaleryBridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent("inventory.json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([InventoryItem].self, from: data) {
            for item in decoded {
                // Reset any interrupted active upload back to queued on relaunch.
                var normalized = item
                if normalized.state == .transferring || normalized.state == .failed {
                    normalized.state = .queued
                }
                itemsByAssetId[normalized.assetId] = normalized
            }
        }
    }

    func allItems() -> [InventoryItem] {
        itemsByAssetId.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    func item(for assetId: String) -> InventoryItem? {
        itemsByAssetId[assetId]
    }

    func mergeDiscoveredAssets(
        _ discovered: [InventoryItem],
        existingPhotoLibraryAssetIds: Set<String>? = nil,
        prunePendingLivePhotoVideos: Bool = false,
    ) -> [InventoryItem] {
        var changed = false
        for candidate in discovered {
            if var existing = itemsByAssetId[candidate.assetId] {
                if !existing.state.isCompletedOnPixel && existing.state != .transferring {
                    let resourceChanged = existing.filename != candidate.filename
                        || existing.byteCount != candidate.byteCount
                        || existing.mimeType != candidate.mimeType
                        || existing.isVideo != candidate.isVideo
                    if resourceChanged {
                        existing.filename = candidate.filename
                        existing.mimeType = candidate.mimeType
                        existing.isVideo = candidate.isVideo
                        existing.byteCount = candidate.byteCount
                        existing.sha256 = nil
                        existing.transferId = nil
                        existing.mediaStoreUri = nil
                        existing.targetFolder = nil
                        existing.uploadedChunks = 0
                        existing.totalChunks = 0
                        existing.lastError = nil
                        existing.state = .queued
                        existing.updatedAt = Date()
                        changed = true
                    } else if existing.state == .discovered {
                        existing.state = .queued
                        existing.updatedAt = Date()
                        changed = true
                    }
                    if existing.phAssetId != candidate.phAssetId || existing.resourceKind != candidate.resourceKind {
                        existing.phAssetId = candidate.phAssetId
                        existing.resourceKind = candidate.resourceKind
                        changed = true
                    }
                    itemsByAssetId[candidate.assetId] = existing
                }
            } else {
                var queued = candidate
                queued.state = .queued
                itemsByAssetId[candidate.assetId] = queued
                changed = true
            }
        }

        if let existingPhotoLibraryAssetIds {
            let missingIds = itemsByAssetId.values
                .filter {
                    !$0.state.isCompletedOnPixel
                        && $0.state != .transferring
                        && !existingPhotoLibraryAssetIds.contains($0.photoLibraryAssetId)
                }
                .map(\.assetId)
            for id in missingIds {
                itemsByAssetId.removeValue(forKey: id)
                changed = true
            }
        }

        if prunePendingLivePhotoVideos {
            let idsToPrune = itemsByAssetId.values
                .filter { $0.isLivePhotoVideo && !$0.state.isCompletedOnPixel && $0.state != .transferring }
                .map(\.assetId)
            for id in idsToPrune {
                itemsByAssetId.removeValue(forKey: id)
                changed = true
            }
        }

        if changed { persist() }
        return allItems()
    }

    func completedAssetIds() -> Set<String> {
        Set(itemsByAssetId.values.filter { $0.state.isCompletedOnPixel }.map(\.assetId))
    }

    func upsert(_ item: InventoryItem, persistNow: Bool = true) {
        itemsByAssetId[item.assetId] = item
        if persistNow {
            persist()
        } else {
            dirtyCount += 1
            if dirtyCount >= 20 {
                persist()
            } else if pendingPersistTask == nil {
                pendingPersistTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    await self?.persistIfDirty()
                }
            }
        }
    }

    func flush() {
        persistIfDirty()
    }

    private func persistIfDirty() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard dirtyCount > 0 else { return }
        persist()
    }

    @discardableResult
    func resetFailedToQueued(assetId: String? = nil) -> Int {
        var resetCount = 0
        for (id, var item) in itemsByAssetId {
            if let assetId, id != assetId {
                continue
            }
            if item.state == .failed {
                item.state = .queued
                item.lastError = nil
                item.updatedAt = Date()
                itemsByAssetId[id] = item
                resetCount += 1
            }
        }
        if resetCount > 0 {
            persist()
        }
        return resetCount
    }

    func removeItems(assetIds: [String]) {
        for id in assetIds {
            itemsByAssetId.removeValue(forKey: id)
        }
        persist()
    }

    func removeItems(photoLibraryAssetIds: Set<String>) {
        guard !photoLibraryAssetIds.isEmpty else { return }
        let matchingAssetIds = itemsByAssetId.values
            .filter { photoLibraryAssetIds.contains($0.photoLibraryAssetId) }
            .map(\.assetId)
        guard !matchingAssetIds.isEmpty else { return }
        removeItems(assetIds: matchingAssetIds)
    }

    func reconcileActiveBackgroundAssets(
        _ activeAssetIds: Set<String>,
        resetOrphanedTransferring: Bool = false,
    ) {
        var changed = false
        for assetId in activeAssetIds {
            if var item = itemsByAssetId[assetId], !item.state.isCompletedOnPixel, item.state != .transferring {
                item.state = .transferring
                itemsByAssetId[assetId] = item
                changed = true
            }
        }
        if resetOrphanedTransferring {
            for (assetId, var item) in itemsByAssetId where item.state == .transferring && !activeAssetIds.contains(assetId) {
                item.state = .queued
                itemsByAssetId[assetId] = item
                changed = true
            }
        }
        if changed { persist() }
    }

    func pendingQueue() -> [InventoryItem] {
        itemsByAssetId.values
            .filter { !$0.state.isCompletedOnPixel }
            .sorted { $0.createdAtISO < $1.createdAtISO }
    }

    private func persist() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        dirtyCount = 0
        let list = allItems()
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(
            to: fileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
        )
    }
}
