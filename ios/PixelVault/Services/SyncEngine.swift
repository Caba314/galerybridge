import ActivityKit
import BackgroundTasks
import Combine
import CryptoKit
import Darwin
import Foundation
import Network
import Photos
import UIKit
import UniformTypeIdentifiers
import WidgetKit

private final class LockedChunkReader: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle

    init(fileURL: URL) throws {
        self.handle = try FileHandle(forReadingFrom: fileURL)
    }

    func readChunk(offset: UInt64, length: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw NSError(
                domain: "GaleryBridge",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Error al leer fragmento en offset \(offset)."],
            )
        }
        return data
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.close()
    }
}

private actor AsyncTransferGate {
    private let maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Error>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
            return
        }
        activeCount = max(0, activeCount - 1)
    }
}

private final class PhotoLibraryObserverBridge: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    var onLibraryChanged: (@Sendable () -> Void)?

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        onLibraryChanged?()
    }
}

private struct ActiveForegroundTransfer {
    let assetId: String
    let photoLibraryAssetId: String
    let filename: String
    let mimeType: String
    let byteCount: Int64
    let sha256: String
    let stagingFileURL: URL
    let transferId: String
    let chunkBytes: Int
    let totalChunks: Int
    var uploadedChunks: Set<Int>
    let endpoint: DiscoveredPixel
    let targetFolder: String?
}

@MainActor
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    @Published private(set) var authorizationStatus: PHAuthorizationStatus
    @Published private(set) var credentials: PairingCredentials? {
        didSet {
            BackgroundTransferCoordinator.shared.updateCachedTlsFingerprint(
                credentials?.tlsFingerprintHex,
                relayBaseUrl: credentials?.relayBaseUrl,
            )
        }
    }
    @Published private(set) var items: [InventoryItem] = []
    @Published private(set) var activeEndpoint: DiscoveredPixel?
    @Published private(set) var pixelFreeBytes: Int64?
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var isCheckingConnection: Bool = false
    @Published private(set) var hasCompletedScan: Bool = false
    @Published private(set) var statusMessage: String = L10n.t("Listo", "Ready")
    @Published private(set) var lastError: String?
    @Published var autoSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoSyncEnabled, forKey: Self.autoSyncKey)
        }
    }
    @Published var preferUneditedOriginals: Bool {
        didSet {
            UserDefaults.standard.set(preferUneditedOriginals, forKey: Self.preferUneditedOriginalsKey)
            if !isSyncing {
                Task { await scanPhotoLibrary() }
            }
        }
    }
    @Published private(set) var monthlyUsedBytes: Int64 = 0
    @Published private(set) var monthlyLimitBytes: Int64 = 45 * 1024 * 1024 * 1024
    @Published private(set) var receiverRetentionDays: Int = 2
    @Published private(set) var isUpdatingRetention: Bool = false
    @Published private(set) var proAccountEmail: String = UserDefaults.standard.string(forKey: "pixelvault.pro_account_email") ?? ""
    @Published var includeLivePhotoVideos: Bool {
        didSet {
            UserDefaults.standard.set(includeLivePhotoVideos, forKey: Self.includeLivePhotoVideosKey)
            if !isSyncing {
                Task { await scanPhotoLibrary() }
            }
        }
    }
    @Published var skipScreenshots: Bool {
        didSet {
            UserDefaults.standard.set(skipScreenshots, forKey: Self.skipScreenshotsKey)
            if !isSyncing {
                Task { await scanPhotoLibrary() }
            }
        }
    }
    @Published var allowCellularSync: Bool {
        didSet {
            UserDefaults.standard.set(allowCellularSync, forKey: Self.allowCellularSyncKey)
            BackgroundTransferCoordinator.shared.updateCellularPolicy(allowCellularSync)
            if !allowCellularSync && !isOnLocalInterface && isSyncing {
                stopSync()
            } else if allowCellularSync && autoSyncEnabled && pendingCount > 0 {
                startAutoSyncIfIdle()
            }
        }
    }
    @Published var autoPromptDeleteAfterSync: Bool {
        didSet {
            UserDefaults.standard.set(autoPromptDeleteAfterSync, forKey: Self.autoPromptDeleteAfterSyncKey)
            if autoPromptDeleteAfterSync {
                lastAutoDeleteDeclinedAssetIds.removeAll()
                Task { await self.triggerAutoDeletePromptIfNeeded() }
            }
        }
    }

    let discovery = PixelDiscoveryService()
    private let inventoryStore = TransferInventoryStore()
    private let photoObserver = PhotoLibraryObserverBridge()
    private let largeAssetGate = AsyncTransferGate(maxConcurrent: 1)
    private var isPhotoObserverRegistered: Bool = false
    private var libraryChangeDebounceTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var previousSyncTask: Task<Void, Never>?
    private var syncGeneration: UInt64 = 0
    private var backgroundHandoffTask: Task<Void, Never>?
    private var backgroundEventChainTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var hadSatisfiedInternet: Bool = true
    private var activeSession: PinnedTlsSession?
    private var activeForegroundTransfers: [String: ActiveForegroundTransfer] = [:]
    private var adoptedToBackgroundAssetIds: Set<String> = []
    private var isForegroundSyncActive: Bool = false
    private var isBackgroundTransferMode: Bool = false
    private var isBackgroundRefilling: Bool = false
    private var liveActivity: Activity<PixelVaultSyncAttributes>?
    private var liveActivityDismissTask: Task<Void, Never>?
    private var currentSyncUpcomingFilenames: [String] = []
    private var currentSyncTotalFiles: Int = 0
    private var currentSyncCompletedFiles: Int = 0
    private var currentSyncRouteLabel: String = "Pixel LAN"
    private var lastLiveActivityUpdateAt: Date = .distantPast
    private var lastUIProgressRefreshAt: Date = .distantPast
    private var lastWidgetTimelineReloadAt: Date = .distantPast
    private var lastLanPromotionProbeAt: Date = .distantPast
    private var isHandlingWidgetTrigger: Bool = false
    private var isHandlingAppActive: Bool = false
    private var isAutoDeletePromptInFlight: Bool = false
    private var lastAutoDeleteDeclinedAssetIds: Set<String> = []
    private var cancellables = Set<AnyCancellable>()
    @Published private(set) var isOnLocalInterface: Bool = true

    private static let largeAssetThresholdBytes: Int64 = 32 * 1024 * 1024
    private static let backgroundLanChunkBytes: Int = 32 * 1024 * 1024
    private static let backgroundRemoteChunkBytes: Int = 16 * 1024 * 1024
    private static let maxBackgroundBatchCount: Int = 50
    private static let maxBackgroundStagedBytes: Int64 = 450 * 1024 * 1024
    private static let autoSyncKey = "pixelvault.auto_sync_enabled"
    private static let preferUneditedOriginalsKey = "pixelvault.prefer_unedited_originals"
    private static let includeLivePhotoVideosKey = "pixelvault.include_live_photo_videos"
    private static let skipScreenshotsKey = "pixelvault.skip_screenshots"
    private static let allowCellularSyncKey = "pixelvault.allow_cellular_sync"
    private static let autoPromptDeleteAfterSyncKey = "pixelvault.auto_prompt_delete_after_sync"

    var photoCount: Int { items.filter { !$0.isVideo }.count }
    var videoCount: Int { items.filter { $0.isVideo }.count }
    var pendingCount: Int { items.filter { !$0.state.isCompletedOnPixel }.count }
    var completedCount: Int { items.filter { $0.state.isCompletedOnPixel }.count }
    var failedCount: Int { items.filter { $0.state == .failed }.count }
    var activeTransferringItems: [InventoryItem] {
        items.filter { $0.state == .transferring }
    }
    var awaitingGooglePhotosItems: [InventoryItem] {
        let grouped = Dictionary(grouping: items, by: \.photoLibraryAssetId)
        let readyPhotoIds = Set(
            grouped.compactMap { photoId, group in
                !group.isEmpty && group.allSatisfy { $0.state.isCompletedOnPixel } ? photoId : nil
            },
        )
        return items.filter {
            ($0.state == .awaitingGooglePhotos || $0.state == .cloudVerified)
                && readyPhotoIds.contains($0.photoLibraryAssetId)
        }
    }
    var currentTransferringItem: InventoryItem? {
        items.first { $0.state == .transferring }
    }

    init() {
        self.authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        self.credentials = KeychainStore.load()
        self.autoSyncEnabled = Self.loadBoolPreference(forKey: Self.autoSyncKey, defaultValue: true)
        self.preferUneditedOriginals = Self.loadBoolPreference(
            forKey: Self.preferUneditedOriginalsKey,
            defaultValue: true,
        )
        self.includeLivePhotoVideos = Self.loadBoolPreference(
            forKey: Self.includeLivePhotoVideosKey,
            defaultValue: true,
        )
        self.skipScreenshots = Self.loadBoolPreference(
            forKey: Self.skipScreenshotsKey,
            defaultValue: false,
        )
        self.allowCellularSync = Self.loadBoolPreference(
            forKey: Self.allowCellularSyncKey,
            defaultValue: true,
        )
        self.autoPromptDeleteAfterSync = Self.loadBoolPreference(
            forKey: Self.autoPromptDeleteAfterSyncKey,
            defaultValue: true,
        )
        discovery.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        BackgroundTransferCoordinator.shared.setEventSink { event in
            Task { @MainActor in
                let engine = SyncEngine.shared
                let previous = engine.backgroundEventChainTask
                engine.backgroundEventChainTask = Task { @MainActor in
                    _ = await previous?.value
                    await engine.handleBackgroundTransferEvent(event)
                }
            }
        }
        startNetworkMonitor()
        registerPhotoLibraryObserverIfAuthorized()
        self.startupTask = Task {
            let activeBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
            await inventoryStore.reconcileActiveBackgroundAssets(
                activeBgIds,
                resetOrphanedTransferring: !self.isForegroundSyncActive,
            )
            BackgroundTransferCoordinator.shared.cleanupOrphanStagingFiles()
            self.items = await inventoryStore.allItems()
            self.updateSyncingIndicator()
            self.recoverLiveActivityCountersIfNeeded(remainingPending: self.pendingCount)
            self.publishWidgetSnapshot()
        }
    }

    private func registerPhotoLibraryObserverIfAuthorized() {
        guard !isPhotoObserverRegistered else { return }
        guard authorizationStatus == .authorized || authorizationStatus == .limited else { return }
        isPhotoObserverRegistered = true
        photoObserver.onLibraryChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePhotoLibraryChanged()
            }
        }
        PHPhotoLibrary.shared().register(photoObserver)
    }

    private func handlePhotoLibraryChanged() {
        libraryChangeDebounceTask?.cancel()
        libraryChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.scanPhotoLibrary()
            if self.credentials != nil && self.autoSyncEnabled && self.pendingCount > 0 && !self.isSyncing {
                self.startAutoSyncIfIdle()
            }
        }
    }

    func onAppActive() async {
        isBackgroundTransferMode = false
        backgroundHandoffTask?.cancel()
        backgroundHandoffTask = nil
        if Self.hasActiveHotspotInterface() {
            isOnLocalInterface = true
        }

        guard !isHandlingAppActive else { return }
        isHandlingAppActive = true
        defer { isHandlingAppActive = false }

        await startupTask?.value

        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        registerPhotoLibraryObserverIfAuthorized()
        credentials = KeychainStore.load()
        discovery.start()

        let activeBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
        await inventoryStore.reconcileActiveBackgroundAssets(
            activeBgIds,
            resetOrphanedTransferring: !isForegroundSyncActive,
        )
        items = await inventoryStore.allItems()
        updateSyncingIndicator()
        recoverLiveActivityCountersIfNeeded(remainingPending: pendingCount)

        if WidgetSnapshotStore.consumePendingWidgetTrigger() {
            await triggerBackupFromWidget()
            return
        }

        guard authorizationStatus == .authorized || authorizationStatus == .limited else {
            statusMessage = "Concede acceso a tu fototeca para iniciar el respaldo."
            if !Activity<PixelVaultSyncAttributes>.activities.isEmpty || liveActivity != nil {
                await reconcileLiveActivityState(lastCompletedFilename: nil, routeLabel: currentSyncRouteLabel)
            }
            return
        }

        await scanPhotoLibrary()

        if let creds = credentials {
            if !activeBgIds.isEmpty && (isOnLocalInterface || allowCellularSync) {
                let tlsSession = PinnedTlsSession(
                    expectedFingerprintHex: creds.tlsFingerprintHex,
                    allowsCellularAccess: allowCellularSync,
                )
                let resolution = await resolveHealthyEndpoint(
                    credentials: creds,
                    tlsSession: tlsSession,
                    allowBonjourWait: false,
                )
                tlsSession.invalidate()
                if let endpoint = resolution.endpoint {
                    activeEndpoint = endpoint
                    currentSyncRouteLabel = endpoint.routeKind.rawValue
                    _ = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
                        endpointHost: endpoint.host,
                        endpointPort: endpoint.port,
                        routeLabel: endpoint.routeKind.rawValue,
                        allowsCellular: allowCellularSync,
                        relayBaseUrl: endpoint.relayBaseUrl,
                        pixelId: endpoint.pixelId ?? credentials?.pixelId,
                    )
                    let remainingBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
                    await inventoryStore.reconcileActiveBackgroundAssets(
                        remainingBgIds,
                        resetOrphanedTransferring: !isForegroundSyncActive,
                    )
                    items = await inventoryStore.allItems()
                    updateSyncingIndicator()
                }
            }

            let finalActiveBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
            if !isForegroundSyncActive && finalActiveBgIds.isEmpty && pendingCount == 0 {
                if failedCount == 0 {
                    lastError = nil
                }
                if !Activity<PixelVaultSyncAttributes>.activities.isEmpty || liveActivity != nil {
                    await dismissAllLiveActivitiesImmediately()
                }
            } else if !isForegroundSyncActive && finalActiveBgIds.isEmpty && (!Activity<PixelVaultSyncAttributes>.activities.isEmpty || liveActivity != nil) && !autoSyncEnabled {
                await dismissAllLiveActivitiesImmediately()
            }
            if !isForegroundSyncActive && finalActiveBgIds.isEmpty && !awaitingGooglePhotosItems.isEmpty && (!autoSyncEnabled || pendingCount == 0) {
                await triggerAutoDeletePromptIfNeeded()
            }

            if autoSyncEnabled && pendingCount > 0 && UIApplication.shared.applicationState == .active && !isBackgroundTransferMode {
                startAutoSyncIfIdle()
            } else if !isSyncing && (isOnLocalInterface || allowCellularSync) {
                Task { _ = await self.checkPixelConnection() }
            }
        } else if !Activity<PixelVaultSyncAttributes>.activities.isEmpty || liveActivity != nil {
            await dismissAllLiveActivitiesImmediately()
        }
    }

    func onAppBackground() async {
        UIApplication.shared.isIdleTimerDisabled = false
        discovery.stop()

        // Acquire a background task IMMEDIATELY before any awaits so iOS does not suspend us
        // mid-startup or mid-scan on the very first cold open.
        var bgTaskId = UIBackgroundTaskIdentifier.invalid
        let endBgTask: @MainActor () -> Void = {
            if bgTaskId != .invalid {
                let id = bgTaskId
                bgTaskId = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "PixelVaultBackgroundHandoff") { [weak self] in
            Task { @MainActor [weak self] in
                self?.backgroundHandoffTask?.cancel()
                self?.publishWidgetSnapshot(forceTimelineReload: false)
                endBgTask()
            }
        }

        backgroundHandoffTask?.cancel()
        backgroundHandoffTask = Task { @MainActor [weak self] in
            guard let self else {
                endBgTask()
                return
            }
            defer { endBgTask() }

            // Ensure initial Keychain/inventory startup finished before evaluating Pro & pending queue.
            await self.startupTask?.value
            self.credentials = KeychainStore.load()
            self.authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

            guard self.isProPlanActive else {
                self.syncTask?.cancel()
                await self.inventoryStore.flush()
                self.items = await self.inventoryStore.allItems()
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
                await self.dismissAllLiveActivitiesImmediately()
                return
            }

            let canReadPhotos = self.authorizationStatus == .authorized || self.authorizationStatus == .limited
            if self.credentials != nil && canReadPhotos {
                // If cold-launch library scan is still running, wait for it so new photos aren't missed on open #1.
                var scanWaitTicks = 0
                while self.isScanning && scanWaitTicks < 80 && !Task.isCancelled {
                    if UIApplication.shared.backgroundTimeRemaining < 10.0 { break }
                    scanWaitTicks += 1
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                // If we haven't scanned yet and queue looks empty on a quick background exit, scan now.
                if self.autoSyncEnabled && self.pendingCount == 0 && !self.isForegroundSyncActive
                    && BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty
                    && UIApplication.shared.backgroundTimeRemaining > 12.0 {
                    await self.scanPhotoLibrary()
                }
            }

            await self.inventoryStore.flush()
            self.items = await self.inventoryStore.allItems()

            let activeBgCount = BackgroundTransferCoordinator.shared.activeAssetIds().count
            let shouldContinueInBackground = self.isProPlanActive
                && self.credentials != nil
                && canReadPhotos
                && (self.isForegroundSyncActive || activeBgCount > 0 || (self.autoSyncEnabled && self.pendingCount > 0))

            guard shouldContinueInBackground else {
                if !Activity<PixelVaultSyncAttributes>.activities.isEmpty || self.liveActivity != nil {
                    await self.dismissAllLiveActivitiesImmediately()
                }
                return
            }

            self.scheduleBackgroundProcessingIfNeeded()

            guard self.allowCellularSync || self.isOnLocalInterface else { return }

            await self.performBackgroundHandoff()
        }
    }

    func scheduleBackgroundProcessingIfNeeded() {
        guard credentials != nil, isProPlanActive else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
            return
        }
        let hasPending = pendingCount > 0 || !BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty
        guard hasPending else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("[BGTask] Submit failed: \(error.localizedDescription)")
        }
    }

    func runBackgroundProcessingTask(_ task: BGProcessingTask) async {
        var didComplete = false
        let finishTask: (Bool) -> Void = { success in
            guard !didComplete else { return }
            didComplete = true
            task.setTaskCompleted(success: success)
        }

        let workTask = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            await self.startupTask?.value
            self.credentials = KeychainStore.load()
            self.authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard let creds = self.credentials,
                  creds.isProPlanActive,
                  self.authorizationStatus == .authorized || self.authorizationStatus == .limited else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
                return true
            }
            guard self.allowCellularSync || self.isOnLocalInterface else {
                self.scheduleBackgroundProcessingIfNeeded()
                return true
            }

            await self.scanPhotoLibrary()
            let tlsSession = PinnedTlsSession(
                expectedFingerprintHex: creds.tlsFingerprintHex,
                allowsCellularAccess: self.allowCellularSync,
            )
            defer { tlsSession.invalidate() }

            let resolution = await self.resolveHealthyEndpoint(
                credentials: creds,
                tlsSession: tlsSession,
                allowBonjourWait: false,
            )
            guard let endpoint = resolution.endpoint else {
                self.scheduleBackgroundProcessingIfNeeded()
                return false
            }

            self.activeEndpoint = endpoint
            self.currentSyncRouteLabel = endpoint.routeKind.rawValue
            let activeJobs = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
                endpointHost: endpoint.host,
                endpointPort: endpoint.port,
                routeLabel: endpoint.routeKind.rawValue,
                allowsCellular: self.allowCellularSync,
                relayBaseUrl: endpoint.relayBaseUrl,
                pixelId: endpoint.pixelId ?? self.credentials?.pixelId,
            )
            await self.prepareAndEnqueueNextBackgroundBatch(
                endpoint: endpoint,
                credentials: creds,
                urlSession: tlsSession.session,
                budgetSeconds: 45,
                ignoreRemainingGraceCheck: true,
                existingActiveJobs: activeJobs,
            )
            await self.inventoryStore.flush()
            self.items = await self.inventoryStore.allItems()
            self.updateSyncingIndicator()
            self.publishWidgetSnapshot(forceTimelineReload: true)
            self.scheduleBackgroundProcessingIfNeeded()
            return true
        }

        task.expirationHandler = { [weak self] in
            workTask.cancel()
            Task { @MainActor [weak self] in
                await self?.inventoryStore.flush()
                self?.scheduleBackgroundProcessingIfNeeded()
                finishTask(false)
            }
        }

        let ok = await workTask.value
        finishTask(ok)
    }

    private func updateSyncingIndicator() {
        isSyncing = isForegroundSyncActive || !BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty
    }

    func triggerSilentBackgroundBackupFromWidget() async {
        guard !isHandlingWidgetTrigger else { return }
        isHandlingWidgetTrigger = true
        defer { isHandlingWidgetTrigger = false }

        var bgTaskId = UIBackgroundTaskIdentifier.invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "GaleryBridgeWidgetSync") {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
        defer {
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }

        await startupTask?.value
        credentials = KeychainStore.load()
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

        guard let creds = credentials else {
            WidgetSnapshotStore.save(
                WidgetSyncSnapshot(
                    pendingCount: 0,
                    completedCount: completedCount,
                    lastFilename: nil,
                    isSyncing: false,
                    statusText: L10n.t("Abre GaleryBridge para vincular tu receptor", "Open GaleryBridge to pair your receiver"),
                    isProPlanActive: false,
                    isPaired: false,
                )
            )
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        guard creds.isProPlanActive else {
            WidgetSnapshotStore.save(
                WidgetSyncSnapshot(
                    pendingCount: pendingCount,
                    completedCount: completedCount,
                    lastFilename: nil,
                    isSyncing: false,
                    statusText: L10n.t("Plan Gratis: toca el widget para abrir la app", "Free Plan: tap widget to open the app"),
                    isProPlanActive: false,
                    isPaired: true,
                )
            )
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        guard authorizationStatus == .authorized || authorizationStatus == .limited else {
            WidgetSnapshotStore.save(
                WidgetSyncSnapshot(
                    pendingCount: 0,
                    completedCount: completedCount,
                    lastFilename: nil,
                    isSyncing: false,
                    statusText: L10n.t("Concede acceso a Fotos en la app", "Grant Photos access in the app"),
                    isProPlanActive: creds.isProPlanActive,
                    isPaired: true,
                )
            )
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        if isSyncing || !BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty {
            publishWidgetSnapshot(forceTimelineReload: true)
            return
        }

        guard allowCellularSync || isOnLocalInterface else {
            WidgetSnapshotStore.save(
                WidgetSyncSnapshot(
                    pendingCount: pendingCount,
                    completedCount: completedCount,
                    lastFilename: nil,
                    isSyncing: false,
                    statusText: L10n.t("En espera de Wi-Fi (datos móviles desactivados)", "Waiting for Wi-Fi (cellular data disabled)"),
                    isProPlanActive: creds.isProPlanActive,
                    isPaired: true,
                )
            )
            WidgetCenter.shared.reloadAllTimelines()
            return
        }

        WidgetSnapshotStore.save(
            WidgetSyncSnapshot(
                pendingCount: pendingCount,
                completedCount: completedCount,
                lastFilename: nil,
                isSyncing: true,
                statusText: L10n.t("Subiendo en segundo plano...", "Uploading in background..."),
                isProPlanActive: creds.isProPlanActive,
                isPaired: true,
            )
        )
        WidgetCenter.shared.reloadAllTimelines()

        await scanPhotoLibrary()
        if pendingCount == 0 {
            statusMessage = items.isEmpty
                ? L10n.t("No hay fotos o videos en la fototeca.", "No photos or videos in library.")
                : L10n.t("Todo el contenido está respaldado en el receptor.", "Everything is backed up on your receiver.")
            publishWidgetSnapshot(forceTimelineReload: true)
            return
        }

        let tlsSession = PinnedTlsSession(
            expectedFingerprintHex: creds.tlsFingerprintHex,
            allowsCellularAccess: allowCellularSync,
        )
        defer { tlsSession.invalidate() }

        let resolution = await resolveHealthyEndpoint(
            credentials: creds,
            tlsSession: tlsSession,
            allowBonjourWait: false,
        )
        guard let endpoint = resolution.endpoint else {
            WidgetSnapshotStore.save(
                WidgetSyncSnapshot(
                    pendingCount: pendingCount,
                    completedCount: completedCount,
                    lastFilename: nil,
                    isSyncing: false,
                    statusText: L10n.t("Receptor no disponible ahora", "Receiver unreachable right now"),
                    isProPlanActive: creds.isProPlanActive,
                    isPaired: true,
                )
            )
            WidgetCenter.shared.reloadAllTimelines()
            scheduleBackgroundProcessingIfNeeded()
            return
        }

        activeEndpoint = endpoint
        currentSyncRouteLabel = endpoint.routeKind.rawValue
        let activeJobs = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
            endpointHost: endpoint.host,
            endpointPort: endpoint.port,
            routeLabel: endpoint.routeKind.rawValue,
            allowsCellular: allowCellularSync,
            relayBaseUrl: endpoint.relayBaseUrl,
            pixelId: endpoint.pixelId ?? creds.pixelId,
        )
        await prepareAndEnqueueNextBackgroundBatch(
            endpoint: endpoint,
            credentials: creds,
            urlSession: tlsSession.session,
            budgetSeconds: 20,
            ignoreRemainingGraceCheck: true,
            existingActiveJobs: activeJobs,
        )
        await inventoryStore.flush()
        items = await inventoryStore.allItems()
        updateSyncingIndicator()
        publishWidgetSnapshot(forceTimelineReload: true)
        scheduleBackgroundProcessingIfNeeded()
    }

    func triggerBackupFromWidget() async {
        guard !isHandlingWidgetTrigger else { return }
        isHandlingWidgetTrigger = true
        defer { isHandlingWidgetTrigger = false }
        _ = WidgetSnapshotStore.consumePendingWidgetTrigger()
        lastAutoDeleteDeclinedAssetIds.removeAll()

        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        credentials = KeychainStore.load()
        if Self.hasActiveHotspotInterface() {
            isOnLocalInterface = true
        }
        discovery.start()
        updateSyncingIndicator()
        print("[SyncEngine] triggerBackupFromWidget paired=\(credentials != nil) auth=\(authorizationStatus.rawValue) pending=\(pendingCount) isSyncing=\(isSyncing)")

        if isSyncing || !BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty {
            await reconcileLiveActivityState(
                lastCompletedFilename: nil,
                routeLabel: activeEndpoint?.routeKind.rawValue ?? currentSyncRouteLabel
            )
            return
        }

        await startOrUpdateLiveActivity(
            PixelVaultSyncAttributes.ContentState(
                statusTitle: L10n.t("Iniciando respaldo...", "Starting backup..."),
                currentFilename: L10n.t("Analizando fototeca", "Scanning photo library"),
                upcomingFilenames: [],
                completedFiles: 0,
                totalFiles: max(pendingCount, 1),
                currentFileChunksDone: 0,
                currentFileTotalChunks: 1,
                overallProgress: 0.02,
                routeLabel: activeEndpoint?.routeKind.rawValue ?? L10n.t("Buscando receptor", "Searching receiver"),
                isFinished: false
            ),
            force: true
        )

        guard authorizationStatus == .authorized || authorizationStatus == .limited else {
            let msg = L10n.t("Concede acceso a tu fototeca en GaleryBridge.", "Grant access to your photo library in GaleryBridge.")
            statusMessage = msg
            await finishLiveActivity(
                title: L10n.t("Permiso de Fotos requerido", "Photos permission required"),
                filename: L10n.t("Abrir GaleryBridge", "Open GaleryBridge"),
                completed: 0,
                total: 1,
                progress: 0,
                routeLabel: L10n.t("Permisos", "Permissions"),
                errorMessage: msg
            )
            return
        }

        guard credentials != nil else {
            let msg = L10n.t("Empareja tu dispositivo receptor primero.", "Pair your receiver device first.")
            statusMessage = msg
            await finishLiveActivity(
                title: L10n.t("Receptor no emparejado", "Receiver not paired"),
                filename: L10n.t("Escanea QR en GaleryBridge", "Scan QR in GaleryBridge"),
                completed: 0,
                total: 1,
                progress: 0,
                routeLabel: L10n.t("Sin vínculo", "Unpaired"),
                errorMessage: msg
            )
            return
        }

        while isScanning {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await scanPhotoLibrary()
        let queue = await inventoryStore.pendingQueue()
        if queue.isEmpty && !isSyncing && syncTask == nil {
            statusMessage = L10n.t("Todo el contenido ya está enviado al receptor.", "All content has already been sent to the receiver.")
            publishWidgetSnapshot(forceTimelineReload: true)
            await finishLiveActivity(
                title: L10n.t("Galería al día", "Gallery up to date"),
                filename: items.first(where: { $0.state.isCompletedOnPixel })?.filename ?? L10n.t("Sin archivos nuevos", "No new files"),
                completed: 1,
                total: 1,
                progress: 1.0,
                routeLabel: activeEndpoint?.routeKind.rawValue ?? L10n.t("Completado", "Complete"),
                errorMessage: nil
            )
            await triggerAutoDeletePromptIfNeeded()
            return
        }

        if !isSyncing {
            startAutoSyncIfIdle()
        }
    }

    func requestPhotoAuthorization() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorizationStatus = status
        registerPhotoLibraryObserverIfAuthorized()
        if status == .authorized || status == .limited {
            await scanPhotoLibrary()
            if credentials != nil && autoSyncEnabled {
                startAutoSyncIfIdle()
            }
        }
    }

    func scanPhotoLibrary() async {
        guard authorizationStatus == .authorized || authorizationStatus == .limited else { return }
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let preferUnedited = preferUneditedOriginals
        let includeLiveVideos = includeLivePhotoVideos
        let skipScreens = skipScreenshots
        let completedAssetIds = await inventoryStore.completedAssetIds()

        let scanResult: (items: [InventoryItem], existingAssetIds: Set<String>) = await Task.detached(priority: .utility) {
            let fetchOptions = PHFetchOptions()
            fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            let fetched = PHAsset.fetchAssets(with: fetchOptions)
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime]

            var list: [InventoryItem] = []
            list.reserveCapacity(max(0, fetched.count - completedAssetIds.count))
            var existingIds = Set<String>()
            existingIds.reserveCapacity(fetched.count)
            fetched.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image || asset.mediaType == .video else { return }
                if skipScreens && asset.mediaType == .image && asset.mediaSubtypes.contains(.photoScreenshot) {
                    return
                }
                existingIds.insert(asset.localIdentifier)
                let isVideo = asset.mediaType == .video
                let primaryCompleted = completedAssetIds.contains(asset.localIdentifier)
                let needsLiveVideo = includeLiveVideos && !isVideo && asset.mediaSubtypes.contains(.photoLive)
                let liveVideoAssetId = "\(asset.localIdentifier)\(InventoryItem.pairedVideoAssetIdSuffix)"
                let liveVideoCompleted = !needsLiveVideo || completedAssetIds.contains(liveVideoAssetId)
                if primaryCompleted && liveVideoCompleted {
                    return
                }

                let resources = PHAssetResource.assetResources(for: asset)
                let createdAtISO = asset.creationDate.map { isoFormatter.string(from: $0) }
                    ?? isoFormatter.string(from: Date())

                if !primaryCompleted,
                   let primary = Self.selectPrimaryResource(
                       from: resources,
                       isVideo: isVideo,
                       preferUneditedOriginals: preferUnedited,
                   )
                {
                    list.append(
                        Self.makeDiscoveredInventoryItem(
                            assetId: asset.localIdentifier,
                            phAssetId: asset.localIdentifier,
                            resourceKind: .primary,
                            resource: primary,
                            isVideo: isVideo,
                            createdAtISO: createdAtISO,
                        ),
                    )
                }

                if needsLiveVideo && !liveVideoCompleted,
                   let pairedVideo = Self.selectPairedVideoResource(
                       from: resources,
                       preferUneditedOriginals: preferUnedited,
                   )
                {
                    list.append(
                        Self.makeDiscoveredInventoryItem(
                            assetId: liveVideoAssetId,
                            phAssetId: asset.localIdentifier,
                            resourceKind: .livePhotoVideo,
                            resource: pairedVideo,
                            isVideo: true,
                            createdAtISO: createdAtISO,
                        ),
                    )
                }
            }
            return (list, existingIds)
        }.value

        items = await inventoryStore.mergeDiscoveredAssets(
            scanResult.items,
            existingPhotoLibraryAssetIds: scanResult.existingAssetIds,
            prunePendingLivePhotoVideos: !includeLiveVideos,
        )
        hasCompletedScan = true
        if pendingCount == 0 {
            statusMessage = items.isEmpty
                ? "No hay fotos ni videos en tu fototeca."
                : "Todo el historial ya fue enviado al receptor."
        }
        publishWidgetSnapshot()
    }

    private nonisolated static func makeDiscoveredInventoryItem(
        assetId: String,
        phAssetId: String,
        resourceKind: InventoryResourceKind,
        resource: PHAssetResource,
        isVideo: Bool,
        createdAtISO: String,
    ) -> InventoryItem {
        let sizeValue = (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
        let mimeType = Self.mimeType(for: resource, isVideo: isVideo)
        return InventoryItem(
            assetId: assetId,
            filename: resource.originalFilename,
            mimeType: mimeType,
            isVideo: isVideo,
            byteCount: sizeValue,
            createdAtISO: createdAtISO,
            sha256: nil,
            transferId: nil,
            mediaStoreUri: nil,
            state: .discovered,
            uploadedChunks: 0,
            totalChunks: 0,
            lastError: nil,
            updatedAt: Date(),
            phAssetId: phAssetId,
            resourceKind: resourceKind,
        )
    }

    @discardableResult
    func pairFromQrURL(_ url: URL, deviceName: String = "") async -> Bool {
        guard (url.scheme?.lowercased() == "galerybridge" || url.scheme?.lowercased() == "pixelvault"),
              url.host?.lowercased() == "pair",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            lastError = "Código QR inválido para GaleryBridge."
            return false
        }
        let items = Dictionary(
            (comps.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let v = item.value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return nil }
                return (item.name.lowercased(), v)
            },
            uniquingKeysWith: { _, latest in latest },
        )
        guard let code = items["code"], code.count == 6 else {
            lastError = "El código QR no contiene un código de 6 dígitos válido."
            return false
        }
        let lanHost = items["host"] ?? ""
        let remoteHost = items["remote"] ?? ""
        let relayUrl = items["relay"] ?? ""
        let port = items["port"].flatMap(Int.init).flatMap { (1...65535).contains($0) ? $0 : nil } ?? 8443

        let primaryHost: String
        let fallbackHost: String?
        if isOnLocalInterface && !lanHost.isEmpty {
            primaryHost = lanHost
            fallbackHost = (!remoteHost.isEmpty && remoteHost != lanHost) ? remoteHost : nil
        } else if !remoteHost.isEmpty {
            primaryHost = remoteHost
            fallbackHost = (!lanHost.isEmpty && lanHost != remoteHost) ? lanHost : nil
        } else {
            primaryHost = lanHost
            fallbackHost = nil
        }
        guard !primaryHost.isEmpty else {
            lastError = "El código QR no incluye una dirección IP válida."
            return false
        }

        let ok = await pairWithPixel(
            host: primaryHost,
            port: port,
            pairingCode: code,
            remoteHost: remoteHost,
            remotePort: port,
            deviceName: deviceName,
            relayBaseUrl: relayUrl,
        )
        if ok { return true }
        if let fallbackHost {
            return await pairWithPixel(
                host: fallbackHost,
                port: port,
                pairingCode: code,
                remoteHost: remoteHost,
                remotePort: port,
                deviceName: deviceName,
                relayBaseUrl: relayUrl,
            )
        }
        return false
    }

    func pairWithPixel(
        host: String,
        port: Int,
        pairingCode: String,
        remoteHost: String,
        remotePort: Int,
        deviceName: String = "",
        relayBaseUrl: String = "",
    ) async -> Bool {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCode = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, port > 0, cleanCode.count == 6 else {
            lastError = "Ingresa el host del receptor y el código de 6 dígitos."
            return false
        }

        lastError = nil
        statusMessage = "Emparejando con el receptor..."

        let tlsSession = PinnedTlsSession(
            expectedFingerprintHex: nil,
            trustOnFirstPairing: true,
            allowsCellularAccess: allowCellularSync,
        )
        defer { tlsSession.invalidate() }

        guard let healthURL = makeURL(host: cleanHost, port: port, path: "/v1/health"),
              let pairURL = makeURL(host: cleanHost, port: port, path: "/v1/pair") else {
            lastError = "Dirección del receptor inválida."
            return false
        }

        do {
            let health: HealthResponse = try await performJSONRequest(
                session: tlsSession.session,
                url: healthURL,
                method: "GET",
                body: Optional<PairRequest>.none,
                token: nil,
                timeoutInterval: 12.0,
            )
            pixelFreeBytes = health.freeBytes
            if let used = health.monthlyUsedBytes { monthlyUsedBytes = max(0, used) }
            if let limit = health.monthlyLimitBytes, limit > 0 { monthlyLimitBytes = limit }
            if let days = health.retentionDays, (1...90).contains(days) { receiverRetentionDays = days }
            if let email = health.proEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                proAccountEmail = email
                UserDefaults.standard.set(email, forKey: "pixelvault.pro_account_email")
            }

            guard let fingerprint = tlsSession.observedFingerprintHex else {
                lastError = "No se pudo verificar el certificado TLS del receptor."
                return false
            }
            tlsSession.updateExpectedFingerprint(fingerprint)

            let trimmedDeviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedDeviceName = trimmedDeviceName.isEmpty ? UIDevice.current.name : trimmedDeviceName
            let pairReq = PairRequest(
                pairingCode: cleanCode,
                deviceName: resolvedDeviceName,
            )
            let pairResp: PairResponse = try await performJSONRequest(
                session: tlsSession.session,
                url: pairURL,
                method: "POST",
                body: pairReq,
                token: nil,
                timeoutInterval: 12.0,
            )

            let cleanRemote = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let pairedOverTailscale = Self.isTailscaleHost(cleanHost)
            let serverTailscaleIp = (pairResp.tailscaleIp ?? health.tailscaleIp)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serverLanIp = (pairResp.lanIp ?? health.lanIp)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serverPort = pairResp.port ?? health.port ?? port

            let resolvedRemoteHost: String = {
                if !cleanRemote.isEmpty { return cleanRemote }
                if pairedOverTailscale { return cleanHost }
                if let tsIp = serverTailscaleIp, !tsIp.isEmpty { return tsIp }
                return ""
            }()
            let resolvedRemotePort: Int = {
                if cleanRemote.isEmpty && (pairedOverTailscale || (serverTailscaleIp?.isEmpty == false)) {
                    return serverPort > 0 ? serverPort : port
                }
                return remotePort > 0 ? remotePort : (serverPort > 0 ? serverPort : 8443)
            }()
            let resolvedLanHost: String? = {
                if !pairedOverTailscale { return cleanHost }
                if let lan = serverLanIp, !lan.isEmpty { return lan }
                return nil
            }()
            let resolvedLanPort: Int? = {
                if !pairedOverTailscale { return port }
                if let lan = serverLanIp, !lan.isEmpty { return serverPort > 0 ? serverPort : port }
                return nil
            }()
            let cleanAlias = health.alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanFolder = pairResp.folderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanE2ee = pairResp.e2eeKey?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasE2eeKey = !(cleanE2ee?.isEmpty ?? true)
            let rawRelay = (pairResp.relayUrl ?? relayBaseUrl)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let cleanRelay: String
            if !rawRelay.isEmpty {
                cleanRelay = rawRelay
            } else if hasE2eeKey {
                cleanRelay = "https://159-54-142-160.sslip.io"
            } else {
                cleanRelay = ""
            }
            let creds = PairingCredentials(
                deviceId: pairResp.deviceId,
                accessToken: pairResp.accessToken,
                pixelId: pairResp.pixelId,
                tlsFingerprintHex: fingerprint,
                remoteHost: resolvedRemoteHost,
                remotePort: resolvedRemotePort,
                lastKnownLanHost: resolvedLanHost,
                lastKnownLanPort: resolvedLanPort,
                pixelAlias: (cleanAlias?.isEmpty == false) ? cleanAlias : nil,
                deviceFolderName: (cleanFolder?.isEmpty == false) ? cleanFolder : nil,
                deviceName: resolvedDeviceName,
                relayBaseUrl: cleanRelay.isEmpty ? nil : cleanRelay,
                e2eeKeyHex: hasE2eeKey ? cleanE2ee : nil,
                isProLicensed: hasE2eeKey,
            )
            try KeychainStore.save(creds)
            credentials = creds
            BackgroundTransferCoordinator.shared.updateCachedTlsFingerprint(fingerprint, relayBaseUrl: creds.relayBaseUrl)
            statusMessage = L10n.t("Emparejado correctamente.", "Paired successfully.")

            if authorizationStatus == .authorized || authorizationStatus == .limited {
                await scanPhotoLibrary()
                startAutoSyncIfIdle()
            }
            return true
        } catch {
            lastError = error.localizedDescription
            statusMessage = L10n.t("Error al emparejar.", "Pairing failed.")
            return false
        }
    }

    func updateRelayUrl(_ rawUrl: String) {
        guard var creds = credentials else { return }
        let clean = rawUrl
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        creds.relayBaseUrl = clean.isEmpty ? nil : clean
        do {
            try KeychainStore.save(creds)
            credentials = creds
            BackgroundTransferCoordinator.shared.updateCachedTlsFingerprint(creds.tlsFingerprintHex, relayBaseUrl: creds.relayBaseUrl)
            lastError = nil
            if !clean.isEmpty && autoSyncEnabled && pendingCount > 0 {
                startAutoSyncIfIdle()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateRemoteRoute(remoteHost: String, remotePort: Int) {
        guard var creds = credentials else { return }
        creds.remoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        creds.remotePort = remotePort > 0 ? remotePort : 8443
        do {
            try KeychainStore.save(creds)
            credentials = creds
            lastError = nil
            if !creds.remoteHost.isEmpty && autoSyncEnabled && pendingCount > 0 {
                startAutoSyncIfIdle()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func updateNetworkRoutes(
        lanHost: String?,
        lanPort: Int?,
        remoteHost: String,
        remotePort: Int,
    ) {
        guard var creds = credentials else { return }
        let cleanLan = lanHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        creds.lastKnownLanHost = cleanLan.isEmpty ? nil : cleanLan
        creds.lastKnownLanPort = cleanLan.isEmpty ? nil : ((lanPort ?? 0) > 0 ? lanPort : 8443)
        creds.remoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        creds.remotePort = remotePort > 0 ? remotePort : 8443
        do {
            try KeychainStore.save(creds)
            credentials = creds
            lastError = nil
            if (!creds.remoteHost.isEmpty || creds.lastKnownLanHost != nil) && autoSyncEnabled && pendingCount > 0 {
                startAutoSyncIfIdle()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func checkPixelConnection() async -> Bool {
        guard let creds = credentials else {
            activeEndpoint = nil
            statusMessage = L10n.t("Vincula un dispositivo receptor para comprobar la conexión.", "Pair a receiver device to check the connection.")
            return false
        }
        if isSyncing {
            return activeEndpoint != nil
        }
        if isCheckingConnection {
            return activeEndpoint != nil
        }
        guard allowCellularSync || isOnLocalInterface else {
            activeEndpoint = nil
            statusMessage = L10n.t("En espera de Wi-Fi (datos móviles desactivados).", "Waiting for Wi-Fi (cellular data disabled).")
            return false
        }

        isCheckingConnection = true
        defer { isCheckingConnection = false }

        lastError = nil
        statusMessage = L10n.t("Comprobando conexión con el receptor...", "Checking connection to receiver...")

        let tlsSession = PinnedTlsSession(
            expectedFingerprintHex: creds.tlsFingerprintHex,
            allowsCellularAccess: allowCellularSync,
        )
        defer { tlsSession.invalidate() }

        let resolution = await resolveHealthyEndpoint(credentials: creds, tlsSession: tlsSession)
        if let endpoint = resolution.endpoint {
            activeEndpoint = endpoint
            lastError = nil
            if endpoint.routeKind == .lan, var updated = credentials,
               updated.lastKnownLanHost != endpoint.host || updated.lastKnownLanPort != endpoint.port {
                updated.lastKnownLanHost = endpoint.host
                updated.lastKnownLanPort = endpoint.port
                try? KeychainStore.save(updated)
                credentials = updated
            }
            statusMessage = pendingCount > 0
                ? L10n.t("Receptor listo vía \(endpoint.routeKind.rawValue). \(pendingCount) pendientes.", "Receiver ready via \(endpoint.routeKind.rawValue). \(pendingCount) pending.")
                : L10n.t("Conectado vía \(endpoint.routeKind.rawValue).", "Connected via \(endpoint.routeKind.rawValue).")
            return true
        } else {
            activeEndpoint = nil
            lastError = resolution.errorDetail
            statusMessage = L10n.t("No se pudo conectar con el receptor.", "Could not connect to receiver.")
            return false
        }
    }

    func updateReceiverRetentionDays(_ days: Int) async -> Bool {
        let clamped = max(1, min(90, days))
        guard let creds = credentials else { return false }
        guard !isUpdatingRetention else { return false }
        isUpdatingRetention = true
        defer { isUpdatingRetention = false }

        let tlsSession = PinnedTlsSession(
            expectedFingerprintHex: creds.tlsFingerprintHex,
            allowsCellularAccess: allowCellularSync,
        )
        defer { tlsSession.invalidate() }

        let usedCachedEndpoint = activeEndpoint != nil
        var endpoint: DiscoveredPixel
        if let active = activeEndpoint {
            endpoint = active
        } else {
            let resolution = await resolveHealthyEndpoint(credentials: creds, tlsSession: tlsSession)
            guard let resolved = resolution.endpoint else {
                lastError = resolution.errorDetail ?? L10n.t(
                    "Conecta con tu receptor para cambiar los días de almacenamiento.",
                    "Connect to your receiver to change retention days.",
                )
                return false
            }
            activeEndpoint = resolved
            endpoint = resolved
        }

        func sendUpdate(to target: DiscoveredPixel) async throws -> RetentionUpdateResponse {
            guard let url = makeURL(for: target, path: "/v1/settings/retention") else {
                throw URLError(.badURL)
            }
            return try await performJSONRequest(
                session: tlsSession.session,
                url: url,
                method: "POST",
                body: RetentionUpdateRequest(retentionDays: clamped),
                token: creds.accessToken,
                timeoutInterval: 12.0,
            )
        }

        do {
            let resp = try await sendUpdate(to: endpoint)
            receiverRetentionDays = resp.retentionDays
            lastError = nil
            return true
        } catch {
            if usedCachedEndpoint {
                activeEndpoint = nil
                let resolution = await resolveHealthyEndpoint(credentials: creds, tlsSession: tlsSession)
                if let freshEndpoint = resolution.endpoint {
                    activeEndpoint = freshEndpoint
                    do {
                        let resp = try await sendUpdate(to: freshEndpoint)
                        receiverRetentionDays = resp.retentionDays
                        lastError = nil
                        return true
                    } catch {
                        lastError = L10n.t(
                            "No se pudo actualizar la retención en el receptor: \(error.localizedDescription)",
                            "Could not update receiver retention: \(error.localizedDescription)",
                        )
                        return false
                    }
                }
            }
            lastError = L10n.t(
                "No se pudo actualizar la retención en el receptor: \(error.localizedDescription)",
                "Could not update receiver retention: \(error.localizedDescription)",
            )
            return false
        }
    }

    func retryFailedItems(assetId: String? = nil) async {
        let count = await inventoryStore.resetFailedToQueued(assetId: assetId)
        items = await inventoryStore.allItems()
        lastError = nil
        if count > 0 || pendingCount > 0 {
            startAutoSyncIfIdle()
        }
        publishWidgetSnapshot()
    }

    func unpair() {
        stopSync()
        KeychainStore.clear()
        credentials = nil
        activeEndpoint = nil
        pixelFreeBytes = nil
        monthlyUsedBytes = 0
        monthlyLimitBytes = 45 * 1024 * 1024 * 1024
        receiverRetentionDays = 2
        proAccountEmail = ""
        UserDefaults.standard.removeObject(forKey: "pixelvault.pro_account_email")
        lastError = nil
        statusMessage = "Emparejamiento eliminado de este iPhone."
        publishWidgetSnapshot(forceTimelineReload: true)
        Task { [weak self] in
            await self?.finishLiveActivity(
                title: "Pixel desvinculado",
                filename: "Sin dispositivo vinculado",
                completed: 0,
                total: 1,
                progress: 0,
                routeLabel: "Sin vínculo",
                errorMessage: nil
            )
        }
    }

    func startAutoSyncIfIdle() {
        guard syncTask == nil, !isForegroundSyncActive else { return }
        guard credentials != nil else { return }
        guard authorizationStatus == .authorized || authorizationStatus == .limited else { return }

        syncGeneration &+= 1
        let generation = syncGeneration
        let priorTask = previousSyncTask
        previousSyncTask = nil

        syncTask = Task { [weak self] in
            if let priorTask {
                _ = await priorTask.value
            }
            guard let self, !Task.isCancelled, self.syncGeneration == generation else { return }
            let needsFollowUp = await self.runSyncLoop(generation: generation)
            if self.syncGeneration == generation {
                self.syncTask = nil
                self.updateSyncingIndicator()
                if needsFollowUp && self.autoSyncEnabled && !self.isBackgroundTransferMode {
                    self.startAutoSyncIfIdle()
                } else if !Task.isCancelled && !self.isBackgroundTransferMode {
                    await self.triggerAutoDeletePromptIfNeeded()
                }
            }
        }
    }

    func stopSync() {
        syncGeneration &+= 1
        let stopGen = syncGeneration
        isBackgroundTransferMode = false
        backgroundHandoffTask?.cancel()
        backgroundHandoffTask = nil
        if Self.hasActiveHotspotInterface() {
            isOnLocalInterface = true
        }
        if let runningTask = syncTask {
            runningTask.cancel()
            previousSyncTask = runningTask
            syncTask = nil
        }
        activeSession?.invalidate()
        activeSession = nil
        activeForegroundTransfers.removeAll()
        adoptedToBackgroundAssetIds.removeAll()
        isForegroundSyncActive = false
        BackgroundTransferCoordinator.shared.cancelAllJobs()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier)
        UIApplication.shared.isIdleTimerDisabled = false
        statusMessage = "Sincronización pausada."

        Task { [weak self] in
            guard let self, self.syncGeneration == stopGen else { return }
            for var item in await self.inventoryStore.allItems() where item.state == .transferring {
                guard self.syncGeneration == stopGen else { return }
                item.state = .queued
                item.updatedAt = Date()
                await self.inventoryStore.upsert(item, persistNow: false)
            }
            guard self.syncGeneration == stopGen else { return }
            await self.inventoryStore.flush()
            guard self.syncGeneration == stopGen else { return }
            self.items = await self.inventoryStore.allItems()
            self.updateSyncingIndicator()
            self.publishWidgetSnapshot(forceTimelineReload: true)
            await self.finishLiveActivity(
                title: "Sincronización pausada",
                filename: self.currentTransferringItem?.filename ?? "En pausa",
                completed: self.currentSyncCompletedFiles,
                total: max(self.currentSyncTotalFiles, 1),
                progress: self.currentSyncTotalFiles > 0 ? Double(self.currentSyncCompletedFiles) / Double(self.currentSyncTotalFiles) : 0,
                routeLabel: self.currentSyncRouteLabel,
                errorMessage: nil
            )
        }
    }

    @discardableResult
    func deleteVerifiedFromIPhone(assetIds: [String]) async -> Bool {
        guard !assetIds.isEmpty else { return false }
        let requestedIds = Set(assetIds)
        let eligiblePhotoIds = Set(
            awaitingGooglePhotosItems
                .filter { requestedIds.contains($0.assetId) || requestedIds.contains($0.photoLibraryAssetId) }
                .map(\.photoLibraryAssetId),
        )
        guard !eligiblePhotoIds.isEmpty else { return false }

        let assetsToDelete = PHAsset.fetchAssets(withLocalIdentifiers: Array(eligiblePhotoIds), options: nil)
        guard assetsToDelete.count > 0 else {
            await inventoryStore.removeItems(photoLibraryAssetIds: eligiblePhotoIds)
            items = await inventoryStore.allItems()
            publishWidgetSnapshot()
            if !isForegroundSyncActive && BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty {
                await dismissAllLiveActivitiesImmediately()
            }
            return true
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assetsToDelete)
            }
            await inventoryStore.removeItems(photoLibraryAssetIds: eligiblePhotoIds)
            lastAutoDeleteDeclinedAssetIds.subtract(requestedIds)
            items = await inventoryStore.allItems()
            statusMessage = "Se eliminaron \(assetsToDelete.count) elementos ya recibidos en el receptor."
            publishWidgetSnapshot()
            if !isForegroundSyncActive && BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty {
                await dismissAllLiveActivitiesImmediately()
            }
            return true
        } catch {
            let nsErr = error as NSError
            let isUserCancelled = (nsErr.domain == PHPhotosErrorDomain && nsErr.code == PHPhotosError.userCancelled.rawValue)
                || nsErr.code == 3072
            if !isUserCancelled {
                lastError = "No se pudieron borrar del iPhone: \(error.localizedDescription)"
            }
            return false
        }
    }

    func triggerAutoDeletePromptIfNeeded() async {
        guard autoPromptDeleteAfterSync else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        guard !isAutoDeletePromptInFlight else { return }
        guard !isForegroundSyncActive && BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty else { return }

        let eligibleIds = awaitingGooglePhotosItems
            .map(\.assetId)
            .filter { !lastAutoDeleteDeclinedAssetIds.contains($0) }
        guard !eligibleIds.isEmpty else { return }

        isAutoDeletePromptInFlight = true
        defer { isAutoDeletePromptInFlight = false }

        let deleted = await deleteVerifiedFromIPhone(assetIds: eligibleIds)
        if !deleted && UIApplication.shared.applicationState == .active {
            lastAutoDeleteDeclinedAssetIds.formUnion(eligibleIds)
        }
    }

    private func runSyncLoop(generation: UInt64) async -> Bool {
        await startupTask?.value
        guard let initialCreds = credentials else { return false }
        let activeBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
        let rawQueue = await inventoryStore.pendingQueue()
            .filter { !activeBgIds.contains($0.assetId) }
        guard syncGeneration == generation else { return false }

        if rawQueue.isEmpty {
            if activeBgIds.isEmpty {
                statusMessage = items.isEmpty
                    ? "No hay fotos o videos en la fototeca."
                    : "Todo el contenido está respaldado en el receptor."
                publishWidgetSnapshot(forceTimelineReload: true)
            } else {
                updateSyncingIndicator()
                statusMessage = "Continuando respaldo en segundo plano (\(activeBgIds.count) en curso)..."
                publishWidgetSnapshot()
            }
            return false
        }

        // Send photos/clips before multi-GB videos so large files don't block the queue.
        let threshold = Self.largeAssetThresholdBytes
        let queue = rawQueue.sorted { lhs, rhs in
            let lhsLarge = lhs.byteCount >= threshold || (lhs.isVideo && lhs.byteCount == 0)
            let rhsLarge = rhs.byteCount >= threshold || (rhs.isVideo && rhs.byteCount == 0)
            if lhsLarge != rhsLarge {
                return !lhsLarge
            }
            return lhs.createdAtISO < rhs.createdAtISO
        }

        isForegroundSyncActive = true
        updateSyncingIndicator()
        lastError = nil
        let hasActiveBatchContext = !activeBgIds.isEmpty
            || liveActivity != nil
            || !Activity<PixelVaultSyncAttributes>.activities.isEmpty
        if hasActiveBatchContext {
            recoverLiveActivityCountersIfNeeded(remainingPending: queue.count + activeBgIds.count)
        }
        if hasActiveBatchContext && currentSyncCompletedFiles > 0 {
            currentSyncTotalFiles = max(currentSyncTotalFiles, currentSyncCompletedFiles + queue.count + activeBgIds.count)
        } else {
            currentSyncTotalFiles = queue.count + activeBgIds.count
            currentSyncCompletedFiles = 0
        }
        currentSyncUpcomingFilenames = Array(queue.dropFirst().prefix(4)).map(\.filename)
        currentSyncRouteLabel = "Buscando Pixel"
        UIApplication.shared.isIdleTimerDisabled = UIApplication.shared.applicationState == .active
        publishWidgetSnapshot(forceTimelineReload: true)

        await updateLiveActivityForItem(
            queue[0],
            chunksDone: queue[0].uploadedChunks,
            totalChunks: max(queue[0].totalChunks, 1),
            title: "Conectando con tu dispositivo receptor...",
            force: true
        )

        var bgTaskId = UIBackgroundTaskIdentifier.invalid
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "PixelVaultSync") {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }

        defer {
            if self.syncGeneration == generation {
                isForegroundSyncActive = false
                updateSyncingIndicator()
                UIApplication.shared.isIdleTimerDisabled = false
                activeSession?.invalidate()
                activeSession = nil
                publishWidgetSnapshot(forceTimelineReload: true)
            }
            if bgTaskId != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskId)
                bgTaskId = .invalid
            }
        }

        guard allowCellularSync || isOnLocalInterface else {
            activeEndpoint = nil
            let msg = "En espera de Wi-Fi (datos móviles desactivados)."
            statusMessage = msg
            await finishLiveActivity(
                title: "Esperando Wi-Fi",
                filename: queue[0].filename,
                completed: 0,
                total: queue.count,
                progress: 0,
                routeLabel: "Solo Wi-Fi",
                errorMessage: nil
            )
            return false
        }

        statusMessage = "Buscando tu dispositivo receptor..."
        let tlsSession = PinnedTlsSession(
            expectedFingerprintHex: initialCreds.tlsFingerprintHex,
            allowsCellularAccess: allowCellularSync,
        )
        activeSession = tlsSession

        let resolution = await resolveHealthyEndpoint(credentials: initialCreds, tlsSession: tlsSession)
        guard let endpoint = resolution.endpoint else {
            activeEndpoint = nil
            lastError = resolution.errorDetail
            let msg = "Pixel no disponible en LAN ni en ruta remota. Elementos en cola: \(queue.count)."
            statusMessage = msg
            await finishLiveActivity(
                title: "Pixel no encontrado",
                filename: queue[0].filename,
                completed: 0,
                total: queue.count,
                progress: 0,
                routeLabel: "Sin conexión",
                errorMessage: resolution.errorDetail ?? msg
            )
            return false
        }

        activeEndpoint = endpoint
        currentSyncRouteLabel = endpoint.routeKind.rawValue
        if endpoint.routeKind == .lan, var updated = credentials,
           updated.lastKnownLanHost != endpoint.host || updated.lastKnownLanPort != endpoint.port {
            updated.lastKnownLanHost = endpoint.host
            updated.lastKnownLanPort = endpoint.port
            try? KeychainStore.save(updated)
            credentials = updated
        }

        statusMessage = "Conectado vía \(endpoint.routeKind.rawValue). Enviando \(queue.count) elementos..."

        let maxConcurrentAssets = isConstrainedPerformanceMode ? 1 : 2
        let urlSession = tlsSession.session
        var currentEndpoint = endpoint
        var completedCount = 0
        var quotaExceededStop = false

        if let first = queue.first {
            currentSyncUpcomingFilenames = Array(queue.dropFirst().prefix(4)).map(\.filename)
            await updateLiveActivityForItem(
                first,
                chunksDone: first.uploadedChunks,
                totalChunks: max(first.totalChunks, 1),
                force: true
            )
        }

        await withTaskGroup(of: (assetId: String, outcome: SingleAssetUploadOutcome).self) { group in
            var nextIndex = 0
            var activeItems: [InventoryItem] = []
            let initialCount = min(maxConcurrentAssets, queue.count)
            while nextIndex < initialCount {
                if isBackgroundTransferMode || quotaExceededStop || Task.isCancelled { break }
                let item = queue[nextIndex]
                nextIndex += 1
                activeItems.append(item)
                let targetEndpoint = currentEndpoint
                group.addTask { @MainActor in
                    let outcome = await self.uploadSingleAsset(
                        item,
                        endpoint: targetEndpoint,
                        credentials: initialCreds,
                        urlSession: urlSession,
                    )
                    return (item.assetId, outcome)
                }
            }

            for await result in group {
                switch result.outcome {
                case .completedOnPixel:
                    completedCount += 1
                    currentSyncCompletedFiles += 1
                case .skippedMissing:
                    currentSyncTotalFiles = max(currentSyncTotalFiles - 1, currentSyncCompletedFiles)
                case .quotaExceeded:
                    quotaExceededStop = true
                    group.cancelAll()
                case .handedOffToBackground, .cancelled, .failed:
                    break
                }
                if let idx = activeItems.firstIndex(where: { $0.assetId == result.assetId }) {
                    activeItems.remove(at: idx)
                }
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }
                if let updated = await inventoryStore.item(for: result.assetId) {
                    refreshItemInMemory(updated, force: true)
                } else {
                    items.removeAll { $0.assetId == result.assetId }
                }
                publishWidgetSnapshot()

                if isBackgroundTransferMode || quotaExceededStop {
                    continue
                }

                // Auto-promote from Relay/Tailscale back to faster Local Wi-Fi when the receiver reappears on LAN.
                if currentEndpoint.routeKind != .lan,
                   isOnLocalInterface,
                   Date().timeIntervalSince(lastLanPromotionProbeAt) >= 30,
                   let lanMatch = discovery.discoveredPixels.first(where: { $0.pixelId == initialCreds.pixelId }),
                   let healthURL = makeURL(for: lanMatch, path: "/v1/health") {
                    lastLanPromotionProbeAt = Date()
                    if let health: HealthResponse = try? await performJSONRequest(
                        session: urlSession,
                        url: healthURL,
                        method: "GET",
                        body: Optional<PairRequest>.none,
                        token: nil,
                        timeoutInterval: 2.0,
                    ), health.pixelId == initialCreds.pixelId {
                        currentEndpoint = lanMatch
                        activeEndpoint = lanMatch
                        currentSyncRouteLabel = lanMatch.routeKind.rawValue
                        if var updated = credentials,
                           updated.lastKnownLanHost != lanMatch.host || updated.lastKnownLanPort != lanMatch.port {
                            updated.lastKnownLanHost = lanMatch.host
                            updated.lastKnownLanPort = lanMatch.port
                            try? KeychainStore.save(updated)
                            credentials = updated
                        }
                    }
                }

                if nextIndex < queue.count {
                    let nextItem = queue[nextIndex]
                    nextIndex += 1
                    activeItems.append(nextItem)
                    currentSyncUpcomingFilenames = Array(queue.dropFirst(nextIndex).prefix(4)).map(\.filename)
                    let displayItem = activeItems.first ?? nextItem
                    await updateLiveActivityForItem(
                        displayItem,
                        chunksDone: displayItem.uploadedChunks,
                        totalChunks: max(displayItem.totalChunks, 1),
                        force: true
                    )
                    let targetEndpoint = currentEndpoint
                    group.addTask { @MainActor in
                        let outcome = await self.uploadSingleAsset(
                            nextItem,
                            endpoint: targetEndpoint,
                            credentials: initialCreds,
                            urlSession: urlSession,
                        )
                        return (nextItem.assetId, outcome)
                    }
                } else if let current = activeItems.first {
                    currentSyncUpcomingFilenames = Array(activeItems.dropFirst().prefix(4)).map(\.filename)
                    await updateLiveActivityForItem(
                        current,
                        chunksDone: current.uploadedChunks,
                        totalChunks: max(current.totalChunks, 1),
                        force: result.outcome == .completedOnPixel
                    )
                }
            }
        }

        await inventoryStore.flush()
        items = await inventoryStore.allItems()
        publishWidgetSnapshot(forceTimelineReload: true)

        let remainingBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
        if !Task.isCancelled && !isBackgroundTransferMode && remainingBgIds.isEmpty {
            let remainingQueue = await inventoryStore.pendingQueue()
            let remaining = remainingQueue.count
            let processedIds = Set(queue.map(\.assetId))
            let newlyArrivedPending = remainingQueue.filter {
                $0.state != .failed && !remainingBgIds.contains($0.assetId) && !processedIds.contains($0.assetId)
            }
            if !quotaExceededStop && autoSyncEnabled && !newlyArrivedPending.isEmpty && (allowCellularSync || isOnLocalInterface) {
                return true
            }

            let batchCompleted = max(currentSyncCompletedFiles, completedCount)
            let total = max(currentSyncTotalFiles, max(batchCompleted + remaining, 1))
            let finishedCount = remaining == 0 ? total : min(batchCompleted, total)
            if !quotaExceededStop {
                if remaining == 0 && failedCount == 0 {
                    lastError = nil
                }
                statusMessage = remaining == 0
                    ? "Respaldo al receptor completado. Verificado en tu dispositivo receptor."
                    : "Finalizado con \(remaining) elementos pendientes."
            }
            await finishLiveActivity(
                title: quotaExceededStop
                    ? L10n.t("Límite mensual alcanzado", "Monthly limit reached")
                    : (remaining == 0 ? "Respaldo completado" : "Finalizado con pendientes"),
                filename: items.first(where: { $0.state.isCompletedOnPixel })?.filename ?? queue.last?.filename ?? "Completado",
                completed: finishedCount,
                total: total,
                progress: remaining == 0 ? 1.0 : Double(finishedCount) / Double(total),
                routeLabel: currentSyncRouteLabel,
                errorMessage: remaining == 0 ? nil : (lastError ?? "\(remaining) archivos pendientes")
            )
        }
        return false
    }

    private func resolveHealthyEndpoint(
        credentials: PairingCredentials,
        tlsSession: PinnedTlsSession,
        allowBonjourWait: Bool = true,
    ) async -> (endpoint: DiscoveredPixel?, errorDetail: String?) {
        var candidates: [DiscoveredPixel] = []
        let hasRemoteRoute = !credentials.remoteHost.isEmpty
        let hasRelayRoute = !(credentials.relayBaseUrl?.isEmpty ?? true) && !(credentials.e2eeKeyHex?.isEmpty ?? true)

        let liveLan = discovery.discoveredPixels.filter {
            $0.pixelId == nil || $0.pixelId == credentials.pixelId
        }

        // 1 & 2. Only prefer/wait for Bonjour LAN discoveries when on a local interface (or if no remote/relay route exists).
        if isOnLocalInterface {
            candidates.append(contentsOf: liveLan)
            let hasCachedLan = !(credentials.lastKnownLanHost?.isEmpty ?? true)
            if allowBonjourWait && candidates.isEmpty {
                let maxTicks = hasCachedLan ? 1 : 5
                let tickNs: UInt64 = hasCachedLan ? 250_000_000 : 400_000_000
                for _ in 0..<maxTicks {
                    if Task.isCancelled { return (nil, nil) }
                    try? await Task.sleep(nanoseconds: tickNs)
                    let arrived = discovery.discoveredPixels.filter {
                        $0.pixelId == nil || $0.pixelId == credentials.pixelId
                    }
                    if !arrived.isEmpty {
                        candidates.append(contentsOf: arrived)
                        break
                    }
                }
            }
        } else if !hasRemoteRoute && !hasRelayRoute {
            candidates.append(contentsOf: liveLan)
        }

        var cachedLanCandidate: DiscoveredPixel?
        if let lanHost = credentials.lastKnownLanHost, !lanHost.isEmpty {
            let lanPort = credentials.lastKnownLanPort ?? 8443
            if !candidates.contains(where: { $0.host == lanHost && $0.port == lanPort }) {
                cachedLanCandidate = DiscoveredPixel(
                    name: "Pixel (LAN)",
                    host: lanHost,
                    port: lanPort,
                    pixelId: credentials.pixelId,
                    alias: credentials.pixelAlias,
                    fingerprintPrefix: nil,
                    routeKind: .lan,
                )
            }
        }

        let remoteCandidate: DiscoveredPixel? = hasRemoteRoute
            ? DiscoveredPixel(
                name: "Pixel (Tailscale)",
                host: credentials.remoteHost,
                port: credentials.remotePort,
                pixelId: credentials.pixelId,
                alias: credentials.pixelAlias,
                fingerprintPrefix: nil,
                routeKind: .remote,
            )
            : nil

        let relayCandidate: DiscoveredPixel? = {
            guard hasRelayRoute,
                  let relayUrl = credentials.relayBaseUrl,
                  let parsed = URL(string: relayUrl),
                  let relayHost = parsed.host,
                  !relayHost.isEmpty else {
                return nil
            }
            tlsSession.updateRelayHost(relayHost)
            return DiscoveredPixel(
                name: "Pixel (Relay E2EE)",
                host: relayHost,
                port: parsed.port ?? 443,
                pixelId: credentials.pixelId,
                alias: credentials.pixelAlias,
                fingerprintPrefix: nil,
                routeKind: .relay,
                relayBaseUrl: relayUrl,
            )
        }()

        // 3 & 4. On cellular/remote networks, probe Tailscale and Relay E2EE FIRST to avoid waiting on stale home LAN IPs.
        if !isOnLocalInterface {
            if let remoteCandidate { candidates.append(remoteCandidate) }
            if let relayCandidate { candidates.append(relayCandidate) }
            if let cachedLanCandidate { candidates.append(cachedLanCandidate) }
        } else {
            if let cachedLanCandidate { candidates.append(cachedLanCandidate) }
            if let remoteCandidate { candidates.append(remoteCandidate) }
            if let relayCandidate { candidates.append(relayCandidate) }
        }

        let probeCandidate: (DiscoveredPixel) async -> (endpoint: DiscoveredPixel?, error: String?) = { candidate in
            guard let url = self.makeURL(for: candidate, path: "/v1/health") else {
                return (nil, "\(candidate.host):\(candidate.port) -> URL inválida")
            }
            do {
                let health: HealthResponse = try await self.performJSONRequest(
                    session: tlsSession.session,
                    url: url,
                    method: "GET",
                    body: Optional<PairRequest>.none,
                    token: nil,
                    timeoutInterval: candidate.routeKind == .lan ? 3.0 : 12.0,
                )
                guard health.pixelId == credentials.pixelId else {
                    return (nil, "\(candidate.host):\(candidate.port) -> Pixel distinto (\(health.pixelId))")
                }
                self.pixelFreeBytes = health.freeBytes
                if let used = health.monthlyUsedBytes { self.monthlyUsedBytes = max(0, used) }
                if let limit = health.monthlyLimitBytes, limit > 0 { self.monthlyLimitBytes = limit }
                if let days = health.retentionDays, (1...90).contains(days) { self.receiverRetentionDays = days }
                if let email = health.proEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                    self.proAccountEmail = email
                    UserDefaults.standard.set(email, forKey: "pixelvault.pro_account_email")
                }
                let trimmedAlias = health.alias?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedAlias = (trimmedAlias?.isEmpty == false) ? trimmedAlias : candidate.alias
                let trimmedTailscale = health.tailscaleIp?.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedLan = health.lanIp?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedPort = health.port ?? (candidate.routeKind == .relay ? 8443 : candidate.port)

                var updated = credentials
                var didChangeCreds = false
                if let resolvedAlias, updated.pixelAlias != resolvedAlias {
                    updated.pixelAlias = resolvedAlias
                    didChangeCreds = true
                }
                if let tsIp = trimmedTailscale, !tsIp.isEmpty,
                   (updated.remoteHost.isEmpty || (Self.isTailscaleHost(updated.remoteHost) && updated.remoteHost != tsIp)) {
                    updated.remoteHost = tsIp
                    updated.remotePort = resolvedPort
                    didChangeCreds = true
                }
                if let lanIp = trimmedLan, !lanIp.isEmpty,
                   (updated.lastKnownLanHost != lanIp || updated.lastKnownLanPort != resolvedPort) {
                    updated.lastKnownLanHost = lanIp
                    updated.lastKnownLanPort = resolvedPort
                    didChangeCreds = true
                }
                if didChangeCreds {
                    try? KeychainStore.save(updated)
                    self.credentials = updated
                }
                if candidate.alias == nil, let resolvedAlias {
                    let enriched = DiscoveredPixel(
                        name: candidate.name,
                        host: candidate.host,
                        port: candidate.port,
                        pixelId: candidate.pixelId,
                        alias: resolvedAlias,
                        fingerprintPrefix: candidate.fingerprintPrefix,
                        routeKind: candidate.routeKind,
                        relayBaseUrl: candidate.relayBaseUrl,
                    )
                    return (enriched, nil)
                }
                return (candidate, nil)
            } catch {
                let nsErr = error as NSError
                let detail = "\(candidate.routeKind.rawValue) (\(candidate.host):\(candidate.port)): \(error.localizedDescription) [\(nsErr.domain):\(nsErr.code)]"
                print("[SyncEngine] Probe failed - \(detail)")
                return (nil, detail)
            }
        }

        var failureDetails: [String] = []
        for candidate in candidates {
            if Task.isCancelled { return (nil, nil) }
            let result = await probeCandidate(candidate)
            if let endpoint = result.endpoint {
                // If we fell back to Relay/Remote while on local Wi-Fi, the /v1/health response
                // both wakes the receiver's Wi-Fi and returns its fresh DHCP lanIp — try direct LAN now!
                if isOnLocalInterface && endpoint.routeKind != .lan,
                   let freshLanHost = self.credentials?.lastKnownLanHost,
                   !freshLanHost.isEmpty {
                    let freshLanPort = self.credentials?.lastKnownLanPort ?? 8443
                    let lanCandidate = DiscoveredPixel(
                        name: "Pixel (LAN)",
                        host: freshLanHost,
                        port: freshLanPort,
                        pixelId: credentials.pixelId,
                        alias: endpoint.alias ?? self.credentials?.pixelAlias,
                        fingerprintPrefix: nil,
                        routeKind: .lan,
                    )
                    let lanResult = await probeCandidate(lanCandidate)
                    if let lanEndpoint = lanResult.endpoint {
                        print("[SyncEngine] Auto-promoted from \(endpoint.routeKind.rawValue) to direct LAN (\(freshLanHost):\(freshLanPort))")
                        return (lanEndpoint, nil)
                    }
                }
                return (endpoint, nil)
            }
            if let error = result.error {
                failureDetails.append(error)
            }
        }

        if let remoteCandidate, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled {
                let retryResult = await probeCandidate(remoteCandidate)
                if let endpoint = retryResult.endpoint {
                    return (endpoint, nil)
                }
                if let error = retryResult.error {
                    failureDetails.append("Reintento \(error)")
                }
            }
        }

        return (nil, failureDetails.isEmpty ? nil : failureDetails.joined(separator: "\n"))
    }

    private var isConstrainedPerformanceMode: Bool {
        let info = ProcessInfo.processInfo
        let thermal = info.thermalState
        return thermal == .serious
            || thermal == .critical
            || info.isLowPowerModeEnabled
            || info.physicalMemory < 4_500_000_000
    }

    private func adaptivePreferredChunkBytes(for routeKind: DiscoveredPixel.RouteKind) -> Int {
        if isConstrainedPerformanceMode {
            return routeKind == .lan ? (4 * 1024 * 1024) : (2 * 1024 * 1024)
        }
        switch routeKind {
        case .lan:
            return 16 * 1024 * 1024
        case .remote, .manual:
            return 8 * 1024 * 1024
        case .relay:
            return 4 * 1024 * 1024
        }
    }

    private func refreshItemInMemory(_ updated: InventoryItem, force: Bool = false) {
        let minInterval: TimeInterval = isConstrainedPerformanceMode ? 0.70 : 0.35
        if !force, Date().timeIntervalSince(lastUIProgressRefreshAt) < minInterval {
            return
        }
        lastUIProgressRefreshAt = Date()
        if let idx = items.firstIndex(where: { $0.assetId == updated.assetId }) {
            items[idx] = updated
        }
    }

    private func completeTransferWithRecovery(
        session: URLSession,
        endpoint: DiscoveredPixel,
        transferId: String,
        byteCount: Int64,
        accessToken: String,
    ) async throws -> CompleteTransferResponse {
        guard let completeURL = makeURL(
            for: endpoint,
            path: "/v1/transfers/\(transferId)/complete",
        ) else {
            throw URLError(.badURL)
        }
        let estimatedSeconds = max(120.0, min(1200.0, Double(byteCount) / 2_500_000.0 + 90.0))
        do {
            return try await performJSONRequest(
                session: session,
                url: completeURL,
                method: "POST",
                body: [String: String](),
                token: accessToken,
                timeoutInterval: estimatedSeconds,
            )
        } catch let err as URLError where err.code == .timedOut || err.code == .networkConnectionLost {
            guard let statusURL = makeURL(
                for: endpoint,
                path: "/v1/transfers/\(transferId)",
            ) else {
                throw err
            }
            let pollDelaysNs: [UInt64] = [3_000_000_000, 5_000_000_000, 7_000_000_000, 10_000_000_000, 10_000_000_000, 10_000_000_000]
            for delayNs in pollDelaysNs {
                try Task.checkCancellation()
                try? await Task.sleep(nanoseconds: delayNs)
                if let statusResp: TransferStatusResponse = try? await performJSONRequest(
                    session: session,
                    url: statusURL,
                    method: "GET",
                    body: Optional<PairRequest>.none,
                    token: accessToken,
                    timeoutInterval: 15.0,
                ) {
                    let parsedState = TransferState(rawValue: statusResp.state)
                    let isDoneOnPixel = parsedState?.isCompletedOnPixel == true || statusResp.state == "purged_from_pixel"
                    if isDoneOnPixel, let sha = statusResp.sha256 {
                        return CompleteTransferResponse(
                            state: statusResp.state,
                            sha256: sha,
                            mediaStoreUri: statusResp.mediaStoreUri ?? "",
                            targetFolder: statusResp.targetFolder,
                        )
                    }
                }
            }
            throw err
        }
    }

    private enum PreparedTransferOutcome {
        case missingAsset
        case missingResource
        case alreadyOnPixel(InventoryItem)
        case ready(item: InventoryItem, stagingURL: URL, beginResp: BeginTransferResponse, totalChunks: Int)
    }

    private func prepareAssetStagingAndBeginTransfer(
        _ initialItem: InventoryItem,
        endpoint: DiscoveredPixel,
        credentials: PairingCredentials,
        urlSession: URLSession,
        preferredChunkBytes: Int?,
    ) async throws -> PreparedTransferOutcome {
        var working = initialItem
        working.state = .transferring
        working.lastError = nil
        working.updatedAt = Date()
        await inventoryStore.upsert(working, persistNow: false)
        refreshItemInMemory(working, force: true)
        statusMessage = "Preparando \(working.filename)..."

        let phAssetId = working.photoLibraryAssetId
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [phAssetId], options: nil)
        guard let asset = fetchResult.firstObject else {
            await inventoryStore.removeItems(photoLibraryAssetIds: [phAssetId])
            return .missingAsset
        }

        let resources = PHAssetResource.assetResources(for: asset)
        let preferUnedited = preferUneditedOriginals
        let selectedResource: PHAssetResource? = working.isLivePhotoVideo
            ? Self.selectPairedVideoResource(from: resources, preferUneditedOriginals: preferUnedited)
            : Self.selectPrimaryResource(
                from: resources,
                isVideo: working.isVideo,
                preferUneditedOriginals: preferUnedited,
            )
        guard let resource = selectedResource else {
            working.state = .failed
            working.lastError = "No se encontró el recurso original."
            working.updatedAt = Date()
            await inventoryStore.upsert(working)
            return .missingResource
        }

        let stagingURL = BackgroundTransferCoordinator.shared.stagingFileURL(for: working.assetId)
        let exported: (byteCount: Int64, sha256Hex: String)
        if let expectedSha = working.sha256,
           !expectedSha.isEmpty,
           let cached = Self.verifyCachedStagingFile(at: stagingURL, expectedByteCount: working.byteCount, expectedSha256: expectedSha) {
            exported = cached
        } else {
            try? FileManager.default.removeItem(at: stagingURL)
            exported = try await exportResourceAndHash(resource: resource, destinationURL: stagingURL)
        }

        working.filename = resource.originalFilename
        working.mimeType = Self.mimeType(for: resource, isVideo: working.isVideo)
        working.byteCount = exported.byteCount
        working.sha256 = exported.sha256Hex
        working.updatedAt = Date()
        await inventoryStore.upsert(working, persistNow: false)

        guard let beginURL = makeURL(for: endpoint, path: "/v1/transfers") else {
            throw URLError(.badURL)
        }
        let beginReq = BeginTransferRequest(
            assetId: working.assetId,
            filename: working.filename,
            mimeType: working.mimeType,
            byteCount: exported.byteCount,
            createdAt: working.createdAtISO,
            sha256: exported.sha256Hex,
            preferredChunkBytes: preferredChunkBytes,
        )
        let beginResp: BeginTransferResponse = try await performJSONRequest(
            session: urlSession,
            url: beginURL,
            method: "POST",
            body: beginReq,
            token: credentials.accessToken,
        )
        working.transferId = beginResp.transferId
        if let folder = beginResp.targetFolder, !folder.isEmpty {
            working.targetFolder = folder
        }

        if beginResp.alreadyReceived {
            try? FileManager.default.removeItem(at: stagingURL)
            working.state = .awaitingGooglePhotos
            working.uploadedChunks = max(working.totalChunks, 1)
            working.totalChunks = max(working.totalChunks, 1)
            working.updatedAt = Date()
            await inventoryStore.upsert(working)
            return .alreadyOnPixel(working)
        }

        let chunkSize = max(beginResp.chunkBytes, 1)
        let totalChunks = exported.byteCount == 0
            ? 0
            : Int((exported.byteCount + Int64(chunkSize) - 1) / Int64(chunkSize))
        let alreadyUploaded = Set(beginResp.receivedChunks ?? [])

        working.totalChunks = totalChunks
        working.uploadedChunks = alreadyUploaded.count
        await inventoryStore.upsert(working, persistNow: totalChunks > 1)
        refreshItemInMemory(working, force: true)
        return .ready(item: working, stagingURL: stagingURL, beginResp: beginResp, totalChunks: totalChunks)
    }

    private enum SingleAssetUploadOutcome {
        case completedOnPixel
        case skippedMissing
        case handedOffToBackground
        case cancelled
        case failed
        case quotaExceeded
    }

    private func uploadSingleAsset(
        _ initialItem: InventoryItem,
        endpoint: DiscoveredPixel,
        credentials: PairingCredentials,
        urlSession: URLSession,
    ) async -> SingleAssetUploadOutcome {
        var working = initialItem
        let stagingURL = BackgroundTransferCoordinator.shared.stagingFileURL(for: working.assetId)
        var preserveStagingOnReturn = false
        defer {
            activeForegroundTransfers.removeValue(forKey: working.assetId)
            let wasAdoptedToBackground = adoptedToBackgroundAssetIds.remove(working.assetId) != nil
                || BackgroundTransferCoordinator.shared.activeAssetIds().contains(working.assetId)
            if !preserveStagingOnReturn && !wasAdoptedToBackground {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        let needsLargeGate = working.byteCount >= Self.largeAssetThresholdBytes || (working.isVideo && working.byteCount == 0)
        var acquiredLargeGate = false

        do {
            if needsLargeGate {
                try await largeAssetGate.acquire()
                acquiredLargeGate = true
            }

            let preferredBgChunkBytes = isBackgroundTransferMode
                ? (endpoint.routeKind == .lan ? Self.backgroundLanChunkBytes : Self.backgroundRemoteChunkBytes)
                : adaptivePreferredChunkBytes(for: endpoint.routeKind)

            let prepared = try await prepareAssetStagingAndBeginTransfer(
                working,
                endpoint: endpoint,
                credentials: credentials,
                urlSession: urlSession,
                preferredChunkBytes: preferredBgChunkBytes,
            )

            switch prepared {
            case .missingAsset, .missingResource:
                if acquiredLargeGate { await largeAssetGate.release() }
                return .skippedMissing
            case .alreadyOnPixel:
                if acquiredLargeGate { await largeAssetGate.release() }
                return .completedOnPixel
            case .ready(let updatedItem, let preparedStagingURL, let beginResp, let totalChunks):
                working = updatedItem
                var uploadedChunkIndices = Set(beginResp.receivedChunks ?? [])
                let chunkSize = max(beginResp.chunkBytes, 1)

                activeForegroundTransfers[working.assetId] = ActiveForegroundTransfer(
                    assetId: working.assetId,
                    photoLibraryAssetId: working.photoLibraryAssetId,
                    filename: working.filename,
                    mimeType: working.mimeType,
                    byteCount: working.byteCount,
                    sha256: working.sha256 ?? "",
                    stagingFileURL: preparedStagingURL,
                    transferId: beginResp.transferId,
                    chunkBytes: chunkSize,
                    totalChunks: totalChunks,
                    uploadedChunks: uploadedChunkIndices,
                    endpoint: endpoint,
                    targetFolder: working.targetFolder,
                )

                if isBackgroundTransferMode {
                    let adopted = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                        assetId: working.assetId,
                        photoLibraryAssetId: working.photoLibraryAssetId,
                        transferId: beginResp.transferId,
                        filename: working.filename,
                        mimeType: working.mimeType,
                        byteCount: working.byteCount,
                        sha256: working.sha256 ?? "",
                        chunkBytes: chunkSize,
                        totalChunks: totalChunks,
                        uploadedChunkIndices: uploadedChunkIndices,
                        stagingFileURL: preparedStagingURL,
                        host: endpoint.host,
                        port: endpoint.port,
                        routeLabel: endpoint.routeKind.rawValue,
                        allowsCellular: allowCellularSync,
                        targetFolder: working.targetFolder,
                        relayBaseUrl: endpoint.relayBaseUrl,
                        pixelId: credentials.pixelId,
                    )
                    preserveStagingOnReturn = adopted
                    updateSyncingIndicator()
                    if acquiredLargeGate { await largeAssetGate.release() }
                    return .handedOffToBackground
                }

                let displayAtStart = currentTransferringItem ?? working
                await updateLiveActivityForItem(
                    displayAtStart,
                    chunksDone: displayAtStart.uploadedChunks,
                    totalChunks: max(displayAtStart.totalChunks, 1)
                )

                var pendingChunks: [(index: Int, offset: UInt64, length: Int, url: URL)] = []
                pendingChunks.reserveCapacity(totalChunks)
                for chunkIndex in 0..<totalChunks where !uploadedChunkIndices.contains(chunkIndex) {
                    let offset = UInt64(chunkIndex) * UInt64(chunkSize)
                    let remaining = working.byteCount - Int64(offset)
                    let length = Int(min(Int64(chunkSize), remaining))
                    guard let chunkURL = makeURL(
                        for: endpoint,
                        path: "/v1/transfers/\(beginResp.transferId)/chunks/\(chunkIndex)",
                    ) else {
                        throw URLError(.badURL)
                    }
                    pendingChunks.append((chunkIndex, offset, length, chunkURL))
                }

                var handedOffMidTransfer = false
                if !pendingChunks.isEmpty {
                    let reader = try LockedChunkReader(fileURL: preparedStagingURL)
                    defer { reader.close() }

                    let maxParallelChunks: Int
                    if isConstrainedPerformanceMode {
                        maxParallelChunks = 1
                    } else {
                        maxParallelChunks = 2
                    }
                    let accessToken = credentials.accessToken
                    let transferIdForCrypto = beginResp.transferId
                    let e2eeKeyForRelay: String? = (endpoint.routeKind == .relay) ? credentials.e2eeKeyHex : nil

                    try await withThrowingTaskGroup(of: Int.self) { group in
                        var nextPos = 0
                        let initialCount = min(maxParallelChunks, pendingChunks.count)
                        while nextPos < initialCount {
                            if isBackgroundTransferMode { break }
                            let job = pendingChunks[nextPos]
                            nextPos += 1
                            group.addTask {
                                try Task.checkCancellation()
                                let rawChunkData = try reader.readChunk(offset: job.offset, length: job.length)
                                let payloadData: Data
                                let isEncrypted: Bool
                                if let keyHex = e2eeKeyForRelay, !keyHex.isEmpty {
                                    payloadData = try E2eeCrypto.encryptChunk(
                                        keyHex: keyHex,
                                        transferId: transferIdForCrypto,
                                        chunkIndex: job.index,
                                        plaintext: rawChunkData,
                                    )
                                    isEncrypted = true
                                } else {
                                    payloadData = rawChunkData
                                    isEncrypted = false
                                }
                                try await Self.retryChunkWithBackoff(maxAttempts: 3) {
                                    let _: PutChunkResponse = try await Self.uploadBinaryChunk(
                                        session: urlSession,
                                        url: job.url,
                                        data: payloadData,
                                        token: accessToken,
                                        isE2eeEncrypted: isEncrypted,
                                    )
                                }
                                return job.index
                            }
                        }

                        for try await completedIdx in group {
                            if Task.isCancelled && !isBackgroundTransferMode {
                                group.cancelAll()
                                throw CancellationError()
                            }
                            uploadedChunkIndices.insert(completedIdx)
                            activeForegroundTransfers[working.assetId]?.uploadedChunks.insert(completedIdx)
                            working.uploadedChunks = uploadedChunkIndices.count
                            working.updatedAt = Date()
                            await inventoryStore.upsert(working, persistNow: false)
                            refreshItemInMemory(working)
                            statusMessage = "Enviando \(working.filename) (\(working.uploadedChunks)/\(totalChunks))..."
                            let displayItem = currentTransferringItem ?? working
                            await updateLiveActivityForItem(
                                displayItem,
                                chunksDone: displayItem.uploadedChunks,
                                totalChunks: max(displayItem.totalChunks, 1)
                            )
                            if isBackgroundTransferMode {
                                handedOffMidTransfer = true
                                continue
                            }
                            if nextPos < pendingChunks.count {
                                let job = pendingChunks[nextPos]
                                nextPos += 1
                                group.addTask {
                                    try Task.checkCancellation()
                                    let rawChunkData = try reader.readChunk(offset: job.offset, length: job.length)
                                    let payloadData: Data
                                    let isEncrypted: Bool
                                    if let keyHex = e2eeKeyForRelay, !keyHex.isEmpty {
                                        payloadData = try E2eeCrypto.encryptChunk(
                                            keyHex: keyHex,
                                            transferId: transferIdForCrypto,
                                            chunkIndex: job.index,
                                            plaintext: rawChunkData,
                                        )
                                        isEncrypted = true
                                    } else {
                                        payloadData = rawChunkData
                                        isEncrypted = false
                                    }
                                    try await Self.retryChunkWithBackoff(maxAttempts: 3) {
                                        let _: PutChunkResponse = try await Self.uploadBinaryChunk(
                                            session: urlSession,
                                            url: job.url,
                                            data: payloadData,
                                            token: accessToken,
                                            isE2eeEncrypted: isEncrypted,
                                        )
                                    }
                                    return job.index
                                }
                            }
                        }
                    }
                }

                if (handedOffMidTransfer || isBackgroundTransferMode) && uploadedChunkIndices.count < totalChunks {
                    let adopted = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                        assetId: working.assetId,
                        photoLibraryAssetId: working.photoLibraryAssetId,
                        transferId: beginResp.transferId,
                        filename: working.filename,
                        mimeType: working.mimeType,
                        byteCount: working.byteCount,
                        sha256: working.sha256 ?? "",
                        chunkBytes: chunkSize,
                        totalChunks: totalChunks,
                        uploadedChunkIndices: uploadedChunkIndices,
                        stagingFileURL: preparedStagingURL,
                        host: endpoint.host,
                        port: endpoint.port,
                        routeLabel: endpoint.routeKind.rawValue,
                        allowsCellular: allowCellularSync,
                        targetFolder: working.targetFolder,
                        relayBaseUrl: endpoint.relayBaseUrl,
                        pixelId: credentials.pixelId,
                    )
                    preserveStagingOnReturn = adopted
                    updateSyncingIndicator()
                    if acquiredLargeGate { await largeAssetGate.release() }
                    return .handedOffToBackground
                }

                statusMessage = totalChunks > 1
                    ? "Verificando \(working.filename) en receptor..."
                    : "Enviando \(working.filename)..."
                let completeResp = try await completeTransferWithRecovery(
                    session: urlSession,
                    endpoint: endpoint,
                    transferId: beginResp.transferId,
                    byteCount: working.byteCount,
                    accessToken: credentials.accessToken,
                )

                guard completeResp.sha256.lowercased() == (working.sha256 ?? "").lowercased() else {
                    throw NSError(
                        domain: "GaleryBridge",
                        code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "El hash SHA-256 verificado no coincide."],
                    )
                }

                working.mediaStoreUri = completeResp.mediaStoreUri
                if let folder = completeResp.targetFolder, !folder.isEmpty {
                    working.targetFolder = folder
                }
                working.state = .awaitingGooglePhotos
                working.lastError = nil
                working.updatedAt = Date()
                await inventoryStore.upsert(working, persistNow: false)
                if endpoint.routeKind != .remote {
                    monthlyUsedBytes += max(0, working.byteCount)
                }
                if acquiredLargeGate {
                    await largeAssetGate.release()
                }
                return .completedOnPixel
            }
        } catch is CancellationError {
            if acquiredLargeGate {
                await largeAssetGate.release()
            }
            let alreadyAdopted = adoptedToBackgroundAssetIds.contains(working.assetId)
                || BackgroundTransferCoordinator.shared.activeAssetIds().contains(working.assetId)
            if alreadyAdopted {
                preserveStagingOnReturn = true
                updateSyncingIndicator()
                return .handedOffToBackground
            } else if isBackgroundTransferMode, let transfer = activeForegroundTransfers[working.assetId] {
                let adopted = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                    assetId: transfer.assetId,
                    photoLibraryAssetId: transfer.photoLibraryAssetId,
                    transferId: transfer.transferId,
                    filename: transfer.filename,
                    mimeType: transfer.mimeType,
                    byteCount: transfer.byteCount,
                    sha256: transfer.sha256,
                    chunkBytes: transfer.chunkBytes,
                    totalChunks: transfer.totalChunks,
                    uploadedChunkIndices: transfer.uploadedChunks,
                    stagingFileURL: transfer.stagingFileURL,
                    host: transfer.endpoint.host,
                    port: transfer.endpoint.port,
                    routeLabel: transfer.endpoint.routeKind.rawValue,
                    allowsCellular: allowCellularSync,
                    targetFolder: transfer.targetFolder,
                    relayBaseUrl: transfer.endpoint.relayBaseUrl,
                    pixelId: transfer.endpoint.pixelId ?? credentials.pixelId,
                )
                preserveStagingOnReturn = adopted
                updateSyncingIndicator()
                return .handedOffToBackground
            } else {
                working.state = .queued
                working.updatedAt = Date()
                await inventoryStore.upsert(working, persistNow: false)
                return .cancelled
            }
        } catch {
            if acquiredLargeGate {
                await largeAssetGate.release()
            }
            let alreadyAdopted = adoptedToBackgroundAssetIds.contains(working.assetId)
                || BackgroundTransferCoordinator.shared.activeAssetIds().contains(working.assetId)
            if alreadyAdopted {
                preserveStagingOnReturn = true
                updateSyncingIndicator()
                return .handedOffToBackground
            } else if isBackgroundTransferMode, let transfer = activeForegroundTransfers[working.assetId] {
                let adopted = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                    assetId: transfer.assetId,
                    photoLibraryAssetId: transfer.photoLibraryAssetId,
                    transferId: transfer.transferId,
                    filename: transfer.filename,
                    mimeType: transfer.mimeType,
                    byteCount: transfer.byteCount,
                    sha256: transfer.sha256,
                    chunkBytes: transfer.chunkBytes,
                    totalChunks: transfer.totalChunks,
                    uploadedChunkIndices: transfer.uploadedChunks,
                    stagingFileURL: transfer.stagingFileURL,
                    host: transfer.endpoint.host,
                    port: transfer.endpoint.port,
                    routeLabel: transfer.endpoint.routeKind.rawValue,
                    allowsCellular: allowCellularSync,
                    targetFolder: transfer.targetFolder,
                    relayBaseUrl: transfer.endpoint.relayBaseUrl,
                    pixelId: transfer.endpoint.pixelId ?? credentials.pixelId,
                )
                preserveStagingOnReturn = adopted
                updateSyncingIndicator()
                return .handedOffToBackground
            } else {
                let nsErr = error as NSError
                let isMonthlyQuotaExceeded = nsErr.domain == "PixelVaultHTTP"
                    && nsErr.code == 429
                    && nsErr.localizedDescription.lowercased().contains("monthly_quota_exceeded")
                if isMonthlyQuotaExceeded {
                    let quotaMsg = L10n.t(
                        "Límite mensual de 45 GB alcanzado. Conecta por Wi-Fi local o Tailscale para transferir sin cuota mensual.",
                        "45 GB monthly limit reached. Connect via local Wi-Fi or Tailscale to transfer without a monthly cap.",
                    )
                    working.state = .queued
                    working.lastError = quotaMsg
                    working.updatedAt = Date()
                    await inventoryStore.upsert(working, persistNow: false)
                    lastError = quotaMsg
                    statusMessage = quotaMsg
                    return .quotaExceeded
                }
                let isTransientRelayBackpressure = nsErr.domain == "PixelVaultHTTP" && [429, 502, 503, 504].contains(nsErr.code)
                let isTransientRouteError = isTransientRelayBackpressure || (nsErr.domain == NSURLErrorDomain && [
                    NSURLErrorNotConnectedToInternet,
                    NSURLErrorNetworkConnectionLost,
                    NSURLErrorCannotConnectToHost,
                    NSURLErrorCannotFindHost,
                    NSURLErrorTimedOut,
                    NSURLErrorDNSLookupFailed,
                ].contains(nsErr.code))
                working.state = isTransientRouteError ? .queued : .failed
                working.lastError = error.localizedDescription
                working.updatedAt = Date()
                await inventoryStore.upsert(working, persistNow: false)
                lastError = "\(working.filename): \(error.localizedDescription)"
                return isTransientRouteError ? .cancelled : .failed
            }
        }
    }

    var isProPlanActive: Bool {
        guard let creds = credentials ?? KeychainStore.load() else { return false }
        return creds.isProPlanActive
    }

    private func performBackgroundHandoff() async {
        // Free-tier policy: both devices must remain open and awake during local Wi-Fi backup.
        // Background URLSession handoff (screen-off 24/7 sync) is exclusive to GaleryBridge Pro.
        guard isProPlanActive else {
            syncTask?.cancel()
            statusMessage = L10n.t(
                "Plan Gratuito: mantén ambos dispositivos encendidos para continuar (activa Pro para respaldo 24/7 en segundo plano).",
                "Free Plan: keep both devices awake to continue (activate Pro for 24/7 background backup).",
            )
            return
        }

        isBackgroundTransferMode = true

        // Give active foreground chunk puts a brief moment to settle into background jobs cleanly.
        for _ in 0..<6 {
            if Task.isCancelled || !isForegroundSyncActive { break }
            if UIApplication.shared.backgroundTimeRemaining < 8.0 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        guard !Task.isCancelled, isBackgroundTransferMode else { return }
        await adoptRemainingForegroundTransfers()
        guard !Task.isCancelled, isBackgroundTransferMode else { return }

        if !Task.isCancelled,
           isBackgroundTransferMode,
           let creds = KeychainStore.load(),
           allowCellularSync || isOnLocalInterface {
            let tlsSession = PinnedTlsSession(
                expectedFingerprintHex: creds.tlsFingerprintHex,
                allowsCellularAccess: allowCellularSync,
            )
            defer { tlsSession.invalidate() }

            let resolvedEndpoint: DiscoveredPixel?
            if let existing = activeEndpoint {
                resolvedEndpoint = existing
            } else {
                let resolution = await resolveHealthyEndpoint(
                    credentials: creds,
                    tlsSession: tlsSession,
                    allowBonjourWait: false,
                )
                resolvedEndpoint = resolution.endpoint
            }

            guard !Task.isCancelled, isBackgroundTransferMode else { return }
            if let endpoint = resolvedEndpoint {
                activeEndpoint = endpoint
                currentSyncRouteLabel = endpoint.routeKind.rawValue
                let activeJobs = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
                    endpointHost: endpoint.host,
                    endpointPort: endpoint.port,
                    routeLabel: endpoint.routeKind.rawValue,
                    allowsCellular: allowCellularSync,
                    relayBaseUrl: endpoint.relayBaseUrl,
                    pixelId: endpoint.pixelId ?? credentials?.pixelId,
                )
                guard !Task.isCancelled, isBackgroundTransferMode else { return }
                let remainingGrace = UIApplication.shared.backgroundTimeRemaining
                let budget = remainingGrace.isFinite ? max(0, min(20.0, remainingGrace - 5.0)) : 16.0
                if budget > 1.0 {
                    await prepareAndEnqueueNextBackgroundBatch(
                        endpoint: endpoint,
                        credentials: creds,
                        urlSession: tlsSession.session,
                        budgetSeconds: budget,
                        ignoreRemainingGraceCheck: false,
                        existingActiveJobs: activeJobs,
                    )
                }
            }
        }

        guard !Task.isCancelled, isBackgroundTransferMode else { return }
        await inventoryStore.flush()
        items = await inventoryStore.allItems()
        updateSyncingIndicator()

        guard !Task.isCancelled, isBackgroundTransferMode else { return }
        let activeSummaries = BackgroundTransferCoordinator.shared.activeJobSummaries()
        recoverLiveActivityCountersIfNeeded(remainingPending: pendingCount)
        if currentSyncTotalFiles == 0 {
            currentSyncTotalFiles = max(pendingCount, 1)
        }
        if let firstSummary = activeSummaries.first,
           let item = await inventoryStore.item(for: firstSummary.assetId) {
            guard !Task.isCancelled, isBackgroundTransferMode else { return }
            statusMessage = "Subiendo en segundo plano (\(activeSummaries.count) activos)..."
            refreshUpcomingFilenames(excludingAssetId: item.assetId)
            await updateLiveActivityForItem(
                item,
                chunksDone: firstSummary.uploadedChunks,
                totalChunks: max(firstSummary.totalChunks, 1),
                title: "Subiendo en segundo plano",
                force: true,
            )
        }
        guard !Task.isCancelled, isBackgroundTransferMode else { return }
        publishWidgetSnapshot(forceTimelineReload: true)
        scheduleBackgroundProcessingIfNeeded()
    }

    private func adoptRemainingForegroundTransfers() async {
        let transfers = Array(activeForegroundTransfers.values)
        for transfer in transfers {
            let adopted = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                assetId: transfer.assetId,
                photoLibraryAssetId: transfer.photoLibraryAssetId,
                transferId: transfer.transferId,
                filename: transfer.filename,
                mimeType: transfer.mimeType,
                byteCount: transfer.byteCount,
                sha256: transfer.sha256,
                chunkBytes: transfer.chunkBytes,
                totalChunks: transfer.totalChunks,
                uploadedChunkIndices: transfer.uploadedChunks,
                stagingFileURL: transfer.stagingFileURL,
                host: transfer.endpoint.host,
                port: transfer.endpoint.port,
                routeLabel: transfer.endpoint.routeKind.rawValue,
                allowsCellular: allowCellularSync,
                targetFolder: transfer.targetFolder,
                relayBaseUrl: transfer.endpoint.relayBaseUrl,
                pixelId: transfer.endpoint.pixelId ?? credentials?.pixelId,
            )
            if adopted {
                adoptedToBackgroundAssetIds.insert(transfer.assetId)
                activeForegroundTransfers.removeValue(forKey: transfer.assetId)
            }
        }
        updateSyncingIndicator()
    }

    private func prepareAndEnqueueNextBackgroundBatch(
        endpoint: DiscoveredPixel,
        credentials: PairingCredentials,
        urlSession: URLSession,
        budgetSeconds: TimeInterval,
        ignoreRemainingGraceCheck: Bool,
        existingActiveJobs: Int,
    ) async {
        guard !isBackgroundRefilling else { return }
        isBackgroundRefilling = true
        defer { isBackgroundRefilling = false }

        let deadline = Date().addingTimeInterval(max(1.0, budgetSeconds))
        let activeBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
        let rawQueue = await inventoryStore.pendingQueue()
            .filter { !activeBgIds.contains($0.assetId) && activeForegroundTransfers[$0.assetId] == nil }
        guard !rawQueue.isEmpty else { return }

        let threshold = Self.largeAssetThresholdBytes
        let queue = rawQueue.sorted { lhs, rhs in
            let lhsLarge = lhs.byteCount >= threshold || (lhs.isVideo && lhs.byteCount == 0)
            let rhsLarge = rhs.byteCount >= threshold || (rhs.isVideo && rhs.byteCount == 0)
            if lhsLarge != rhsLarge {
                return !lhsLarge
            }
            return lhs.createdAtISO < rhs.createdAtISO
        }

        let constrained = isConstrainedPerformanceMode
        let preferredChunkBytes: Int
        if constrained {
            preferredChunkBytes = endpoint.routeKind == .lan
                ? (8 * 1024 * 1024)
                : (4 * 1024 * 1024)
        } else {
            preferredChunkBytes = endpoint.routeKind == .lan
                ? Self.backgroundLanChunkBytes
                : Self.backgroundRemoteChunkBytes
        }

        var totalJobsQueued = existingActiveJobs
        var stagedBytes = BackgroundTransferCoordinator.shared.stagedDiskBytes()
        var candidates: [InventoryItem] = []

        for item in queue {
            if totalJobsQueued + candidates.count >= Self.maxBackgroundBatchCount { break }
            if stagedBytes > 0 && (stagedBytes + max(item.byteCount, 0)) > Self.maxBackgroundStagedBytes {
                if item.byteCount >= Self.largeAssetThresholdBytes {
                    continue
                }
                break
            }
            candidates.append(item)
            stagedBytes += max(item.byteCount, 0)
        }

        guard !candidates.isEmpty else { return }

        let maxParallelPrep = constrained ? 1 : 3
        await withTaskGroup(of: Void.self) { group in
            var nextIdx = 0

            while nextIdx < min(maxParallelPrep, candidates.count) {
                if Task.isCancelled || Date() >= deadline { break }
                if !ignoreRemainingGraceCheck && UIApplication.shared.backgroundTimeRemaining < 5.0 { break }
                let item = candidates[nextIdx]
                nextIdx += 1
                group.addTask { @MainActor in
                    await self.stageAndEnqueueSingleBackgroundItem(
                        item,
                        endpoint: endpoint,
                        credentials: credentials,
                        urlSession: urlSession,
                        preferredChunkBytes: preferredChunkBytes,
                    )
                }
            }

            for await _ in group {
                if nextIdx >= candidates.count || Task.isCancelled || Date() >= deadline { continue }
                if !ignoreRemainingGraceCheck && UIApplication.shared.backgroundTimeRemaining < 5.0 { continue }
                let item = candidates[nextIdx]
                nextIdx += 1
                group.addTask { @MainActor in
                    await self.stageAndEnqueueSingleBackgroundItem(
                        item,
                        endpoint: endpoint,
                        credentials: credentials,
                        urlSession: urlSession,
                        preferredChunkBytes: preferredChunkBytes,
                    )
                }
            }
        }
        updateSyncingIndicator()
    }

    private func stageAndEnqueueSingleBackgroundItem(
        _ item: InventoryItem,
        endpoint: DiscoveredPixel,
        credentials: PairingCredentials,
        urlSession: URLSession,
        preferredChunkBytes: Int,
    ) async {
        do {
            let prepared = try await prepareAssetStagingAndBeginTransfer(
                item,
                endpoint: endpoint,
                credentials: credentials,
                urlSession: urlSession,
                preferredChunkBytes: preferredChunkBytes,
            )
            switch prepared {
            case .missingAsset, .missingResource, .alreadyOnPixel:
                return
            case .ready(let updated, let stagingURL, let beginResp, let totalChunks):
                _ = BackgroundTransferCoordinator.shared.enqueueOrAdoptTransfer(
                    assetId: updated.assetId,
                    photoLibraryAssetId: updated.photoLibraryAssetId,
                    transferId: beginResp.transferId,
                    filename: updated.filename,
                    mimeType: updated.mimeType,
                    byteCount: updated.byteCount,
                    sha256: updated.sha256 ?? "",
                    chunkBytes: max(beginResp.chunkBytes, 1),
                    totalChunks: totalChunks,
                    uploadedChunkIndices: Set(beginResp.receivedChunks ?? []),
                    stagingFileURL: stagingURL,
                    host: endpoint.host,
                    port: endpoint.port,
                    routeLabel: endpoint.routeKind.rawValue,
                    allowsCellular: allowCellularSync,
                    targetFolder: updated.targetFolder,
                    relayBaseUrl: endpoint.relayBaseUrl,
                    pixelId: endpoint.pixelId ?? credentials.pixelId,
                )
            }
        } catch {
            var failedItem = item
            failedItem.state = .queued
            failedItem.lastError = error.localizedDescription
            failedItem.updatedAt = Date()
            await inventoryStore.upsert(failedItem, persistNow: false)
        }
    }

    func handleBackgroundTransferEvent(_ event: BackgroundTransferEvent) async {
        switch event {
        case .chunkProgress(let assetId, let uploadedChunks, let totalChunks, let filename, let routeLabel):
            if var item = await inventoryStore.item(for: assetId) {
                item.state = .transferring
                item.uploadedChunks = uploadedChunks
                item.totalChunks = totalChunks
                item.lastError = nil
                item.updatedAt = Date()
                await inventoryStore.upsert(item, persistNow: false)
                refreshItemInMemory(item)
                currentSyncRouteLabel = routeLabel
                statusMessage = UIApplication.shared.applicationState == .active
                    ? "Enviando \(filename) (\(uploadedChunks)/\(totalChunks))..."
                    : "Subiendo en segundo plano: \(filename) (\(uploadedChunks)/\(totalChunks))"
                refreshUpcomingFilenames(excludingAssetId: item.assetId)
                await updateLiveActivityForItem(
                    item,
                    chunksDone: uploadedChunks,
                    totalChunks: max(totalChunks, 1),
                    title: UIApplication.shared.applicationState == .active ? "Respaldando galería" : "Subiendo en segundo plano",
                )
            }
            updateSyncingIndicator()
            publishWidgetSnapshot()

        case .jobCompleted(let assetId, let transferId, let mediaStoreUri, let targetFolder, _, let totalChunks):
            var completedFilename: String?
            if var item = await inventoryStore.item(for: assetId) {
                completedFilename = item.filename
                item.state = .awaitingGooglePhotos
                item.transferId = transferId
                item.mediaStoreUri = mediaStoreUri
                if let targetFolder, !targetFolder.isEmpty {
                    item.targetFolder = targetFolder
                }
                item.uploadedChunks = max(totalChunks, 1)
                item.totalChunks = max(totalChunks, 1)
                item.lastError = nil
                item.updatedAt = Date()
                await inventoryStore.upsert(item, persistNow: false)
                refreshItemInMemory(item, force: true)
            }
            recoverLiveActivityCountersIfNeeded()
            currentSyncCompletedFiles += 1
            updateSyncingIndicator()
            let bgDone = BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty && !isForegroundSyncActive
            if bgDone {
                await inventoryStore.flush()
                items = await inventoryStore.allItems()
                if pendingCount == 0 {
                    if failedCount == 0 {
                        lastError = nil
                    }
                    statusMessage = L10n.t(
                        "Respaldo completado. Verificado en tu dispositivo receptor.",
                        "Backup complete. Verified on your receiver device.",
                    )
                }
            }
            publishWidgetSnapshot(forceTimelineReload: bgDone)
            await reconcileLiveActivityState(lastCompletedFilename: completedFilename, routeLabel: currentSyncRouteLabel)
            if bgDone {
                await triggerAutoDeletePromptIfNeeded()
            }

        case .jobCompleteNeedsVerification(let assetId, let transferId, let sha256, let host, let port, let relayBaseUrl, let pixelId, let errorMessage):
            guard let creds = KeychainStore.load() else { return }
            let tlsSession = PinnedTlsSession(
                expectedFingerprintHex: creds.tlsFingerprintHex,
                allowsCellularAccess: allowCellularSync,
            )
            defer { tlsSession.invalidate() }

            let verifyEndpoint: DiscoveredPixel? = {
                if let relay = relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !relay.isEmpty {
                    return DiscoveredPixel(
                        name: "Relay",
                        host: host,
                        port: port,
                        pixelId: (pixelId?.isEmpty == false) ? pixelId : creds.pixelId,
                        fingerprintPrefix: nil,
                        routeKind: .relay,
                        relayBaseUrl: relay,
                    )
                }
                return nil
            }()
            let statusURL = verifyEndpoint.flatMap { makeURL(for: $0, path: "/v1/transfers/\(transferId)") }
                ?? makeURL(host: host, port: port, path: "/v1/transfers/\(transferId)")

            if let statusURL,
               let statusResp: TransferStatusResponse = try? await performJSONRequest(
                   session: tlsSession.session,
                   url: statusURL,
                   method: "GET",
                   body: Optional<PairRequest>.none,
                   token: creds.accessToken,
                   timeoutInterval: 15.0,
               ) {
                let parsedState = TransferState(rawValue: statusResp.state)
                let isDoneOnPixel = parsedState?.isCompletedOnPixel == true || statusResp.state == "purged_from_pixel"
                if isDoneOnPixel, let remoteSha = statusResp.sha256, remoteSha.lowercased() == sha256.lowercased() {
                    BackgroundTransferCoordinator.shared.removeJob(assetId: assetId)
                    var completedFilename: String?
                    if var item = await inventoryStore.item(for: assetId) {
                        completedFilename = item.filename
                        item.state = .awaitingGooglePhotos
                        item.transferId = transferId
                        item.mediaStoreUri = statusResp.mediaStoreUri ?? ""
                        if let folder = statusResp.targetFolder, !folder.isEmpty {
                            item.targetFolder = folder
                        }
                        item.uploadedChunks = max(item.totalChunks, 1)
                        item.lastError = nil
                        item.updatedAt = Date()
                        await inventoryStore.upsert(item)
                    }
                    recoverLiveActivityCountersIfNeeded()
                    currentSyncCompletedFiles += 1
                    items = await inventoryStore.allItems()
                    updateSyncingIndicator()
                    if BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty && !isForegroundSyncActive && pendingCount == 0 {
                        if failedCount == 0 {
                            lastError = nil
                        }
                        statusMessage = "Respaldo al receptor completado. Verificado en tu dispositivo receptor."
                    }
                    publishWidgetSnapshot(forceTimelineReload: true)
                    await reconcileLiveActivityState(lastCompletedFilename: completedFilename, routeLabel: currentSyncRouteLabel)
                    if !isForegroundSyncActive && BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty {
                        await triggerAutoDeletePromptIfNeeded()
                    }
                    return
                }
            }
            lastError = errorMessage
            if UIApplication.shared.applicationState == .active,
               (allowCellularSync || isOnLocalInterface) {
                let resolution = await resolveHealthyEndpoint(
                    credentials: creds,
                    tlsSession: tlsSession,
                    allowBonjourWait: false,
                )
                if let endpoint = resolution.endpoint {
                    activeEndpoint = endpoint
                    currentSyncRouteLabel = endpoint.routeKind.rawValue
                    _ = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
                        endpointHost: endpoint.host,
                        endpointPort: endpoint.port,
                        routeLabel: endpoint.routeKind.rawValue,
                        allowsCellular: allowCellularSync,
                        relayBaseUrl: endpoint.relayBaseUrl,
                        pixelId: endpoint.pixelId ?? credentials?.pixelId,
                    )
                }
            }
            items = await inventoryStore.allItems()
            updateSyncingIndicator()
            publishWidgetSnapshot()

        case .jobFailed(let assetId, let filename, let errorMessage, let needsEndpointRefresh):
            if !needsEndpointRefresh {
                BackgroundTransferCoordinator.shared.removeJob(assetId: assetId)
                if var item = await inventoryStore.item(for: assetId) {
                    item.state = .failed
                    item.lastError = errorMessage
                    item.updatedAt = Date()
                    await inventoryStore.upsert(item)
                }
                lastError = "\(filename): \(errorMessage)"
                items = await inventoryStore.allItems()
                updateSyncingIndicator()
                publishWidgetSnapshot(forceTimelineReload: true)
                await reconcileLiveActivityState(lastCompletedFilename: filename, routeLabel: currentSyncRouteLabel)
            } else {
                updateSyncingIndicator()
                publishWidgetSnapshot()
            }

        case .eventsDrained(let activeJobCount, let inFlightTaskCount, let systemCompletionHandler):
            final class DrainCompletionGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var didCallSystemCompletion = false
                private var systemCompletionHandler: (@Sendable () -> Void)?
                private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
                private var workTask: Task<Void, Never>?

                init(systemCompletionHandler: (@Sendable () -> Void)?) {
                    self.systemCompletionHandler = systemCompletionHandler
                }

                func setBgTaskId(_ id: UIBackgroundTaskIdentifier) {
                    lock.lock()
                    bgTaskId = id
                    lock.unlock()
                }

                func setWorkTask(_ task: Task<Void, Never>) {
                    lock.lock()
                    let alreadyDone = didCallSystemCompletion
                    workTask = task
                    lock.unlock()
                    if alreadyDone {
                        task.cancel()
                    }
                }

                func callSystemCompletionOnce() {
                    lock.lock()
                    guard !didCallSystemCompletion else {
                        lock.unlock()
                        return
                    }
                    didCallSystemCompletion = true
                    let handler = systemCompletionHandler
                    systemCompletionHandler = nil
                    lock.unlock()
                    handler?()
                }

                func cancelWorkAndFinish() {
                    lock.lock()
                    let task = workTask
                    lock.unlock()
                    task?.cancel()
                    callSystemCompletionOnce()
                    endBgTaskOnce()
                }

                func endBgTaskOnce() {
                    lock.lock()
                    let id = bgTaskId
                    bgTaskId = .invalid
                    lock.unlock()
                    if id != .invalid {
                        if Thread.isMainThread {
                            MainActor.assumeIsolated {
                                UIApplication.shared.endBackgroundTask(id)
                            }
                        } else {
                            DispatchQueue.main.async {
                                UIApplication.shared.endBackgroundTask(id)
                            }
                        }
                    }
                }
            }

            let drainGuard = DrainCompletionGuard(systemCompletionHandler: systemCompletionHandler)
            let startedBgTaskId = UIApplication.shared.beginBackgroundTask(withName: "PixelVaultBgDrain") {
                drainGuard.cancelWorkAndFinish()
            }
            drainGuard.setBgTaskId(startedBgTaskId)
            defer {
                drainGuard.callSystemCompletionOnce()
                drainGuard.endBgTaskOnce()
            }

            let drainWorkTask = Task { @MainActor in
                await startupTask?.value
                if activeJobCount == 0 {
                    let pendingIsEmpty = await inventoryStore.pendingQueue().isEmpty
                    if pendingIsEmpty {
                        await inventoryStore.flush()
                        items = await inventoryStore.allItems()
                        updateSyncingIndicator()
                        scheduleBackgroundProcessingIfNeeded()
                        if failedCount == 0 {
                            lastError = nil
                        }
                        statusMessage = "Respaldo al receptor completado. Verificado en tu dispositivo receptor."
                        publishWidgetSnapshot(forceTimelineReload: true)
                        await reconcileLiveActivityState(lastCompletedFilename: nil, routeLabel: currentSyncRouteLabel)
                        return
                    }
                }

                if let creds = KeychainStore.load(), allowCellularSync || isOnLocalInterface {
                    let tlsSession = PinnedTlsSession(
                        expectedFingerprintHex: creds.tlsFingerprintHex,
                        allowsCellularAccess: allowCellularSync,
                    )
                    defer { tlsSession.invalidate() }

                    let resolution = await resolveHealthyEndpoint(
                        credentials: creds,
                        tlsSession: tlsSession,
                        allowBonjourWait: false,
                    )
                    guard !Task.isCancelled else { return }
                    if let endpoint = resolution.endpoint {
                        activeEndpoint = endpoint
                        currentSyncRouteLabel = endpoint.routeKind.rawValue

                        var updatedActiveJobs = activeJobCount
                        let needsRefresh = BackgroundTransferCoordinator.shared.hasJobsNeedingEndpointRefresh()
                        if activeJobCount > 0 && (inFlightTaskCount == 0 || needsRefresh) {
                            updatedActiveJobs = await BackgroundTransferCoordinator.shared.reconcileAndResumeIfNeeded(
                                endpointHost: endpoint.host,
                                endpointPort: endpoint.port,
                                routeLabel: endpoint.routeKind.rawValue,
                                allowsCellular: allowCellularSync,
                                relayBaseUrl: endpoint.relayBaseUrl,
                                pixelId: endpoint.pixelId ?? credentials?.pixelId,
                            )
                        }
                        guard !Task.isCancelled else { return }

                        if UIApplication.shared.applicationState != .active && autoSyncEnabled {
                            let remainingGrace = UIApplication.shared.backgroundTimeRemaining
                            let budget = remainingGrace.isFinite ? max(0, min(10.0, remainingGrace - 6.0)) : 8.0
                            if budget > 1.0 {
                                await prepareAndEnqueueNextBackgroundBatch(
                                    endpoint: endpoint,
                                    credentials: creds,
                                    urlSession: tlsSession.session,
                                    budgetSeconds: budget,
                                    ignoreRemainingGraceCheck: false,
                                    existingActiveJobs: updatedActiveJobs,
                                )
                            }
                        } else if UIApplication.shared.applicationState == .active && autoSyncEnabled && pendingCount > 0 {
                            startAutoSyncIfIdle()
                        }
                    }
                }

                guard !Task.isCancelled else { return }
                await inventoryStore.flush()
                items = await inventoryStore.allItems()
                updateSyncingIndicator()
                scheduleBackgroundProcessingIfNeeded()
                publishWidgetSnapshot(forceTimelineReload: true)
                await reconcileLiveActivityState(lastCompletedFilename: nil, routeLabel: currentSyncRouteLabel)
            }
            drainGuard.setWorkTask(drainWorkTask)
            await drainWorkTask.value
        }
    }

    private nonisolated static func verifyCachedStagingFile(
        at url: URL,
        expectedByteCount: Int64,
        expectedSha256: String,
    ) -> (byteCount: Int64, sha256Hex: String)? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              expectedByteCount <= 0 || fileSize == expectedByteCount else {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var readBytes: Int64 = 0
        while true {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            readBytes += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex.lowercased() == expectedSha256.lowercased() else { return nil }
        return (readBytes, hex)
    }

    private func exportResourceAndHash(
        resource: PHAssetResource,
        destinationURL: URL,
    ) async throws -> (byteCount: Int64, sha256Hex: String) {
        try Task.checkCancellation()

        FileManager.default.createFile(
            atPath: destinationURL.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        )
        let handle = try FileHandle(forWritingTo: destinationURL)

        final class ProgressThrottleBox: @unchecked Sendable {
            private let lock = NSLock()
            private var lastPct: Int = -10

            func shouldEmit(_ pct: Int) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard pct - lastPct >= 5 else { return false }
                lastPct = pct
                return true
            }
        }

        let progressThrottle = ProgressThrottleBox()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { [weak self] progress in
            guard progress > 0.01 && progress < 0.99 else { return }
            let pct = Int((progress * 100.0).rounded())
            guard progressThrottle.shouldEmit(pct) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isForegroundSyncActive else { return }
                self.statusMessage = L10n.t(
                    "Descargando original de iCloud (\(pct)%)...",
                    "Downloading original from iCloud (\(pct)%)...",
                )
            }
        }

        final class ExportRequestBox: @unchecked Sendable {
            private let lock = NSLock()
            private let handle: FileHandle
            private var hasher = SHA256()
            private var totalBytes: Int64 = 0
            private var writeError: Error?
            private var requestId: PHAssetResourceDataRequestID?
            private var cancelled = false
            private var handleClosed = false
            private var didResume = false
            private var continuation: CheckedContinuation<(byteCount: Int64, sha256Hex: String), Error>?

            init(handle: FileHandle) {
                self.handle = handle
            }

            func start(
                resource: PHAssetResource,
                options: PHAssetResourceRequestOptions,
                continuation: CheckedContinuation<(byteCount: Int64, sha256Hex: String), Error>,
            ) {
                lock.lock()
                if cancelled {
                    didResume = true
                    if !handleClosed {
                        handleClosed = true
                        try? handle.close()
                    }
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                lock.unlock()

                let rid = PHAssetResourceManager.default().requestData(for: resource, options: options) { [weak self] data in
                    self?.append(data)
                } completionHandler: { [weak self] error in
                    self?.finish(error: error)
                }

                lock.lock()
                requestId = rid
                let shouldCancelNow = cancelled
                lock.unlock()
                if shouldCancelNow {
                    PHAssetResourceManager.default().cancelDataRequest(rid)
                }
            }

            private func append(_ data: Data) {
                lock.lock()
                defer { lock.unlock() }
                guard !cancelled && !handleClosed && writeError == nil else { return }
                do {
                    try handle.write(contentsOf: data)
                    hasher.update(data: data)
                    totalBytes += Int64(data.count)
                } catch {
                    writeError = error
                }
            }

            private func finish(error: Error?) {
                lock.lock()
                if !handleClosed {
                    handleClosed = true
                    try? handle.close()
                }
                guard !didResume else {
                    lock.unlock()
                    return
                }
                didResume = true
                let cont = continuation
                continuation = nil
                let capturedError = writeError
                let capturedBytes = totalBytes
                let digest = hasher.finalize()
                lock.unlock()

                if let error {
                    cont?.resume(throwing: error)
                } else if let capturedError {
                    cont?.resume(throwing: capturedError)
                } else {
                    let hex = digest.map { String(format: "%02x", $0) }.joined()
                    cont?.resume(returning: (capturedBytes, hex))
                }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let rid = requestId
                if !handleClosed {
                    handleClosed = true
                    try? handle.close()
                }
                let cont: CheckedContinuation<(byteCount: Int64, sha256Hex: String), Error>?
                if !didResume, let existing = continuation {
                    didResume = true
                    continuation = nil
                    cont = existing
                } else {
                    cont = nil
                }
                lock.unlock()

                if let rid {
                    PHAssetResourceManager.default().cancelDataRequest(rid)
                }
                cont?.resume(throwing: CancellationError())
            }
        }

        let box = ExportRequestBox(handle: handle)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.start(resource: resource, options: options, continuation: continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func performJSONRequest<Body: Encodable, Response: Decodable>(
        session: URLSession,
        url: URL,
        method: String,
        body: Body?,
        token: String?,
        timeoutInterval: TimeInterval? = nil,
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }

        let (data, rawResponse) = try await session.data(for: request)
        guard let http = rawResponse as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            let serverMsg = (try? JSONDecoder().decode(ServerErrorResponse.self, from: data))?.error
            throw NSError(
                domain: "PixelVaultHTTP",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: serverMsg ?? "HTTP \(http.statusCode)"],
            )
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    nonisolated private static func uploadBinaryChunk<Response: Decodable>(
        session: URLSession,
        url: URL,
        data: Data,
        token: String,
        isE2eeEncrypted: Bool = false,
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        if isE2eeEncrypted {
            request.setValue("1", forHTTPHeaderField: "X-PixelVault-E2EE")
        }

        let (responseData, rawResponse) = try await session.upload(for: request, from: data)
        guard let http = rawResponse as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            let serverMsg = (try? JSONDecoder().decode(ServerErrorResponse.self, from: responseData))?.error
            throw NSError(
                domain: "PixelVaultHTTP",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: serverMsg ?? "HTTP \(http.statusCode)"],
            )
        }
        return try JSONDecoder().decode(Response.self, from: responseData)
    }

    nonisolated private static func retryChunkWithBackoff<T: Sendable>(
        maxAttempts: Int,
        operation: @Sendable () async throws -> T,
    ) async throws -> T {
        var attempt = 0
        var delayNs: UInt64 = 1_000_000_000
        while true {
            attempt += 1
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let nsErr = error as NSError
                let isTransient429 = nsErr.domain == "PixelVaultHTTP"
                    && nsErr.code == 429
                    && !nsErr.localizedDescription.lowercased().contains("monthly_quota_exceeded")
                if nsErr.domain == "PixelVaultHTTP",
                   (400...499).contains(nsErr.code),
                   nsErr.code != 408,
                   !isTransient429 {
                    throw error
                }
                if attempt >= maxAttempts {
                    throw error
                }
                try? await Task.sleep(nanoseconds: delayNs)
                delayNs *= 2
            }
        }
    }

    private func retryWithBackoff<T>(
        maxAttempts: Int,
        operation: () async throws -> T,
    ) async throws -> T {
        var attempt = 0
        var delayNs: UInt64 = 1_000_000_000
        while true {
            attempt += 1
            do {
                return try await operation()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt >= maxAttempts {
                    throw error
                }
                try? await Task.sleep(nanoseconds: delayNs)
                delayNs *= 2
            }
        }
    }

    private func makeURL(for endpoint: DiscoveredPixel, path: String) -> URL? {
        if endpoint.routeKind == .relay,
           let relayBase = endpoint.relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !relayBase.isEmpty,
           let pid = endpoint.pixelId ?? credentials?.pixelId,
           !pid.isEmpty {
            let base = relayBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(base)/r/\(pid)\(path)")
        }
        return makeURL(host: endpoint.host, port: endpoint.port, path: path)
    }

    private func makeURL(host: String, port: Int, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        components.path = path
        return components.url
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let hasLocalWifi = path.usesInterfaceType(.wifi)
                || path.usesInterfaceType(.wiredEthernet)
                || path.availableInterfaces.contains(where: { $0.type == .wifi || $0.type == .wiredEthernet })
                || Self.hasActiveHotspotInterface()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOnLocal = self.isOnLocalInterface
                let wasSatisfied = self.hadSatisfiedInternet
                self.isOnLocalInterface = hasLocalWifi
                self.hadSatisfiedInternet = satisfied

                if !satisfied {
                    if hasLocalWifi {
                        // Modem lost WAN internet, but local Wi-Fi LAN is still connected:
                        // keep LAN backups running, or switch from Relay/Tailscale to local LAN.
                        let wasNonLan = self.activeEndpoint != nil && self.activeEndpoint?.routeKind != .lan
                        if wasNonLan {
                            self.activeEndpoint = nil
                            if self.isForegroundSyncActive {
                                self.stopSync()
                            }
                        }
                        if UIApplication.shared.applicationState == .active,
                           self.credentials != nil,
                           self.autoSyncEnabled,
                           self.pendingCount > 0 {
                            self.startAutoSyncIfIdle()
                        }
                        return
                    }
                    self.activeEndpoint = nil
                    if self.isForegroundSyncActive {
                        self.stopSync()
                        self.statusMessage = L10n.t("Sin conexión de red. Se reanudará al reconectar.", "No network connection. Will resume when reconnected.")
                    }
                    return
                }

                // Internet just came back online: reset any transient failures and resume pending backups.
                if !wasSatisfied && satisfied {
                    self.lastError = nil
                    if self.failedCount > 0 {
                        await self.retryFailedItems()
                        return
                    }
                }

                let canSyncOnCurrentNetwork = hasLocalWifi || self.allowCellularSync

                if wasOnLocal && !hasLocalWifi {
                    let wasLanEndpoint = self.activeEndpoint?.routeKind == .lan
                    if wasLanEndpoint {
                        self.activeEndpoint = nil
                    }
                    if !self.allowCellularSync {
                        if self.isForegroundSyncActive {
                            self.stopSync()
                            self.statusMessage = L10n.t("En espera de Wi-Fi (datos móviles desactivados).", "Waiting for Wi-Fi (cellular data disabled).")
                        }
                        return
                    }
                    // Switched from Wi-Fi to cellular mid-sync while uploading to a home LAN IP:
                    // cancel the stale LAN loop and immediately re-resolve over Tailscale/Relay.
                    if self.isForegroundSyncActive && wasLanEndpoint {
                        self.stopSync()
                        if UIApplication.shared.applicationState == .active,
                           self.credentials != nil,
                           self.pendingCount > 0 {
                            self.startAutoSyncIfIdle()
                        }
                        return
                    }
                }

                if UIApplication.shared.applicationState == .active,
                   canSyncOnCurrentNetwork,
                   self.credentials != nil,
                   self.autoSyncEnabled,
                   self.pendingCount > 0 {
                    self.startAutoSyncIfIdle()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.pixelvault.ios.netmonitor"))
        pathMonitor = monitor
    }

    private nonisolated static func hasActiveHotspotInterface() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let iface = current.pointee
            let flags = Int32(iface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            if isUp, isRunning,
               let addr = iface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: iface.ifa_name)
                if name.hasPrefix("bridge") {
                    return true
                }
            }
            ptr = iface.ifa_next
        }
        return false
    }

    private nonisolated static func loadBoolPreference(forKey key: String, defaultValue: Bool) -> Bool {
        if UserDefaults.standard.object(forKey: key) == nil {
            return defaultValue
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    private nonisolated static func isTailscaleHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasSuffix(".ts.net") {
            return true
        }
        let parts = lower.split(separator: ".")
        guard parts.count == 4,
              let first = Int(parts[0]),
              let second = Int(parts[1]),
              Int(parts[2]) != nil,
              Int(parts[3]) != nil else {
            return false
        }
        return first == 100 && (64...127).contains(second)
    }

    private nonisolated static func selectPrimaryResource(
        from resources: [PHAssetResource],
        isVideo: Bool,
        preferUneditedOriginals: Bool,
    ) -> PHAssetResource? {
        if isVideo {
            let preferredTypes: [PHAssetResourceType] = preferUneditedOriginals
                ? [.video, .fullSizeVideo]
                : [.fullSizeVideo, .video]
            for type in preferredTypes {
                if let match = resources.first(where: { $0.type == type }) {
                    return match
                }
            }
            return nil
        }

        if preferUneditedOriginals {
            for type in [PHAssetResourceType.photo, .alternatePhoto] {
                if let rawMatch = resources.first(where: { $0.type == type && isRawDngResource($0) }) {
                    return rawMatch
                }
            }
        }

        let preferredTypes: [PHAssetResourceType] = preferUneditedOriginals
            ? [.photo, .fullSizePhoto, .alternatePhoto]
            : [.fullSizePhoto, .photo, .alternatePhoto]
        for type in preferredTypes {
            if let match = resources.first(where: { $0.type == type }) {
                return match
            }
        }
        return nil
    }

    private nonisolated static func selectPairedVideoResource(
        from resources: [PHAssetResource],
        preferUneditedOriginals: Bool,
    ) -> PHAssetResource? {
        let preferredTypes: [PHAssetResourceType] = preferUneditedOriginals
            ? [.pairedVideo, .fullSizePairedVideo]
            : [.fullSizePairedVideo, .pairedVideo]
        for type in preferredTypes {
            if let match = resources.first(where: { $0.type == type }) {
                return match
            }
        }
        return nil
    }

    private nonisolated static func isRawDngResource(_ resource: PHAssetResource) -> Bool {
        let uti = resource.uniformTypeIdentifier.lowercased()
        if uti == "com.adobe.raw-image" || uti.contains("raw-image") {
            return true
        }
        if let utType = UTType(resource.uniformTypeIdentifier), utType.conforms(to: .rawImage) {
            return true
        }
        return (resource.originalFilename as NSString).pathExtension.lowercased() == "dng"
    }

    private nonisolated static func mimeType(for resource: PHAssetResource, isVideo: Bool) -> String {
        if let utType = UTType(resource.uniformTypeIdentifier),
           let preferred = utType.preferredMIMEType {
            return preferred
        }
        let ext = (resource.originalFilename as NSString).pathExtension.lowercased()
        switch ext {
        case "heic", "heif": return "image/heic"
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "dng": return "image/x-adobe-dng"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        default: return isVideo ? "video/mp4" : "image/jpeg"
        }
    }

    private func publishWidgetSnapshot(forceTimelineReload: Bool = false) {
        let completed = items.filter { $0.state.isCompletedOnPixel }.count
        let lastFile = currentTransferringItem?.filename
            ?? items.first(where: { $0.state.isCompletedOnPixel })?.filename
        let snapshot = WidgetSyncSnapshot(
            pendingCount: pendingCount,
            completedCount: completed,
            lastFilename: lastFile,
            isSyncing: isSyncing,
            statusText: statusMessage,
            updatedAt: Date(),
            isProPlanActive: credentials?.isProPlanActive ?? false,
            isPaired: credentials != nil
        )
        WidgetSnapshotStore.save(snapshot)
        let now = Date()
        if forceTimelineReload || !isSyncing || now.timeIntervalSince(lastWidgetTimelineReloadAt) >= 12 {
            lastWidgetTimelineReloadAt = now
            WidgetCenter.shared.reloadTimelines(ofKind: "PixelVaultQuickBackupWidget")
        }
        print("[WidgetSnapshot] total=\(items.count) pending=\(pendingCount) completed=\(completed) last=\(lastFile ?? "none")")
    }

    private func recoverLiveActivityCountersIfNeeded(remainingPending: Int? = nil) {
        if let existing = liveActivity ?? Activity<PixelVaultSyncAttributes>.activities.first {
            liveActivity = existing
            let state = existing.content.state
            if currentSyncTotalFiles == 0 && state.totalFiles > 0 {
                currentSyncTotalFiles = state.totalFiles
            }
            if currentSyncCompletedFiles == 0 && state.completedFiles > 0 {
                currentSyncCompletedFiles = state.completedFiles
            }
            if currentSyncRouteLabel == "Pixel LAN" && !state.routeLabel.isEmpty {
                currentSyncRouteLabel = state.routeLabel
            }
        }
        if let remainingPending {
            let minimumTotal = currentSyncCompletedFiles + remainingPending
            if currentSyncTotalFiles < minimumTotal {
                currentSyncTotalFiles = minimumTotal
            }
        }
        if currentSyncTotalFiles > 0 && currentSyncCompletedFiles > currentSyncTotalFiles {
            currentSyncTotalFiles = currentSyncCompletedFiles
        }
    }

    private func reconcileLiveActivityState(lastCompletedFilename: String?, routeLabel: String?) async {
        let remainingPending = await inventoryStore.pendingQueue().count
        let activeBgCount = BackgroundTransferCoordinator.shared.activeAssetIds().count
        recoverLiveActivityCountersIfNeeded(remainingPending: remainingPending)

        if activeBgCount == 0 && !isForegroundSyncActive {
            if remainingPending == 0 {
                if failedCount == 0 {
                    lastError = nil
                }
                statusMessage = "Respaldo al receptor completado. Verificado en tu dispositivo receptor."
                let total = max(currentSyncTotalFiles, max(currentSyncCompletedFiles, 1))
                await finishLiveActivity(
                    title: "Respaldo completado",
                    filename: lastCompletedFilename ?? items.first(where: { $0.state.isCompletedOnPixel })?.filename ?? "Completado",
                    completed: total,
                    total: total,
                    progress: 1.0,
                    routeLabel: routeLabel ?? currentSyncRouteLabel,
                    errorMessage: nil
                )
            } else if !Activity<PixelVaultSyncAttributes>.activities.isEmpty || liveActivity != nil {
                let total = max(currentSyncTotalFiles, max(currentSyncCompletedFiles + remainingPending, 1))
                let completed = min(currentSyncCompletedFiles, total)
                let progress = Double(completed) / Double(total)
                await finishLiveActivity(
                    title: failedCount > 0 ? "Finalizado con pendientes" : "Sincronización pausada",
                    filename: lastCompletedFilename ?? items.first(where: { $0.state.isCompletedOnPixel })?.filename ?? "Pendientes: \(remainingPending)",
                    completed: completed,
                    total: total,
                    progress: progress,
                    routeLabel: routeLabel ?? currentSyncRouteLabel,
                    errorMessage: failedCount > 0 ? (lastError ?? "\(remainingPending) archivos pendientes") : nil
                )
            }
        } else if let firstSummary = BackgroundTransferCoordinator.shared.activeJobSummaries().first,
                  let item = await inventoryStore.item(for: firstSummary.assetId) {
            currentSyncTotalFiles = max(currentSyncTotalFiles, currentSyncCompletedFiles + remainingPending, 1)
            if let routeLabel, !routeLabel.isEmpty {
                currentSyncRouteLabel = routeLabel
            }
            refreshUpcomingFilenames(excludingAssetId: item.assetId)
            await updateLiveActivityForItem(
                item,
                chunksDone: firstSummary.uploadedChunks,
                totalChunks: max(firstSummary.totalChunks, 1),
                title: UIApplication.shared.applicationState == .active ? "Respaldando galería" : "Subiendo en segundo plano",
                force: true
            )
        }
    }

    private func refreshUpcomingFilenames(excludingAssetId: String? = nil) {
        let activeBgIds = BackgroundTransferCoordinator.shared.activeAssetIds()
        var seenAssetIds: Set<String> = []
        if let excludingAssetId {
            seenAssetIds.insert(excludingAssetId)
        }
        var upcoming: [String] = []
        for item in items where activeBgIds.contains(item.assetId) && !item.state.isCompletedOnPixel {
            if seenAssetIds.insert(item.assetId).inserted {
                upcoming.append(item.filename)
                if upcoming.count >= 3 {
                    currentSyncUpcomingFilenames = upcoming
                    return
                }
            }
        }
        for item in items where !item.state.isCompletedOnPixel && item.state != .failed {
            if seenAssetIds.insert(item.assetId).inserted {
                upcoming.append(item.filename)
                if upcoming.count >= 3 {
                    break
                }
            }
        }
        currentSyncUpcomingFilenames = upcoming
    }

    private func updateLiveActivityForItem(
        _ item: InventoryItem,
        chunksDone: Int,
        totalChunks: Int,
        title: String = "Respaldando galería",
        force: Bool = false
    ) async {
        recoverLiveActivityCountersIfNeeded(remainingPending: pendingCount)
        let total = max(currentSyncTotalFiles, max(currentSyncCompletedFiles, 1))
        let clampedCompleted = min(currentSyncCompletedFiles, total)
        let chunkFraction = totalChunks > 0 ? Double(min(chunksDone, totalChunks)) / Double(totalChunks) : 0
        let overall = min(1.0, (Double(clampedCompleted) + chunkFraction) / Double(total))
        let state = PixelVaultSyncAttributes.ContentState(
            statusTitle: title,
            currentFilename: item.filename,
            upcomingFilenames: currentSyncUpcomingFilenames,
            completedFiles: clampedCompleted,
            totalFiles: total,
            currentFileChunksDone: chunksDone,
            currentFileTotalChunks: max(totalChunks, 1),
            overallProgress: overall,
            routeLabel: currentSyncRouteLabel,
            isFinished: false
        )
        await startOrUpdateLiveActivity(state, force: force)
    }

    private func startOrUpdateLiveActivity(
        _ state: PixelVaultSyncAttributes.ContentState,
        force: Bool = false
    ) async {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            print("[LiveActivity] Activities disabled by iOS Settings")
            return
        }

        liveActivityDismissTask?.cancel()
        liveActivityDismissTask = nil

        if let tracked = liveActivity, tracked.activityState != .active {
            liveActivity = nil
        }

        let activeActivities = Activity<PixelVaultSyncAttributes>.activities.filter { $0.activityState == .active }
        if let existing = liveActivity ?? activeActivities.first {
            liveActivity = existing
            // Clean up any accidental duplicate activities.
            for extra in activeActivities where extra.id != existing.id {
                await extra.end(nil, dismissalPolicy: .immediate)
            }
            if !force, Date().timeIntervalSince(lastLiveActivityUpdateAt) < 0.45 {
                return
            }
            lastLiveActivityUpdateAt = Date()
            let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(1800))
            await existing.update(content)
            return
        }

        if isHandlingWidgetTrigger {
            var waitAttempts = 0
            while UIApplication.shared.applicationState != .active && waitAttempts < 30 {
                waitAttempts += 1
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let existing = Activity<PixelVaultSyncAttributes>.activities.first(where: { $0.activityState == .active }) {
                liveActivity = existing
                let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(1800))
                await existing.update(content)
                return
            }
        }

        guard UIApplication.shared.applicationState == .active else {
            print("[LiveActivity] Skipped request because app state=\(UIApplication.shared.applicationState.rawValue)")
            return
        }

        let attributes = PixelVaultSyncAttributes(deviceName: UIDevice.current.name)
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(1800))
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            liveActivity = activity
            lastLiveActivityUpdateAt = Date()
            print("[LiveActivity] Started id=\(activity.id) file=\(state.currentFilename)")
        } catch {
            print("[LiveActivity] Request failed: \(error.localizedDescription)")
        }
    }

    private func finishLiveActivity(
        title: String,
        filename: String,
        completed: Int,
        total: Int,
        progress: Double,
        routeLabel: String,
        errorMessage: String?
    ) async {
        liveActivityDismissTask?.cancel()
        liveActivityDismissTask = nil

        var targets = Activity<PixelVaultSyncAttributes>.activities
        if let tracked = liveActivity, !targets.contains(where: { $0.id == tracked.id }) {
            targets.append(tracked)
        }
        let safeTotal = max(total, 1)
        let safeCompleted = min(max(completed, 0), safeTotal)
        let state = PixelVaultSyncAttributes.ContentState(
            statusTitle: title,
            currentFilename: filename,
            upcomingFilenames: [],
            completedFiles: safeCompleted,
            totalFiles: safeTotal,
            currentFileChunksDone: 1,
            currentFileTotalChunks: 1,
            overallProgress: min(max(progress, 0), 1.0),
            routeLabel: routeLabel,
            isFinished: true,
            errorMessage: errorMessage
        )
        let content = ActivityContent(state: state, staleDate: nil)
        currentSyncCompletedFiles = 0
        currentSyncTotalFiles = 0
        currentSyncUpcomingFilenames = []
        lastLiveActivityUpdateAt = Date()

        guard !targets.isEmpty else {
            liveActivity = nil
            return
        }

        if UIApplication.shared.applicationState != .active {
            for target in targets {
                await target.end(content, dismissalPolicy: .immediate)
                print("[LiveActivity] Ended immediately (background) id=\(target.id) title=\(title)")
            }
            liveActivity = nil
            return
        }

        // Show completion briefly in foreground, then force immediate dismissal so iOS never leaves it stuck.
        for target in targets where target.activityState == .active {
            await target.update(content)
        }
        let targetIds = Set(targets.map(\.id))
        liveActivityDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self,
                  !Task.isCancelled,
                  !self.isForegroundSyncActive,
                  BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty else {
                return
            }
            var currentTargets = Activity<PixelVaultSyncAttributes>.activities.filter { targetIds.contains($0.id) }
            if let tracked = self.liveActivity,
               targetIds.contains(tracked.id),
               !currentTargets.contains(where: { $0.id == tracked.id }) {
                currentTargets.append(tracked)
            }
            for target in currentTargets {
                guard !Task.isCancelled,
                      !self.isForegroundSyncActive,
                      BackgroundTransferCoordinator.shared.activeAssetIds().isEmpty else {
                    return
                }
                await target.end(content, dismissalPolicy: .immediate)
                print("[LiveActivity] Ended immediately after brief completion id=\(target.id) title=\(title)")
            }
            if let tracked = self.liveActivity, targetIds.contains(tracked.id) {
                self.liveActivity = nil
            }
        }
    }

    private func dismissAllLiveActivitiesImmediately() async {
        liveActivityDismissTask?.cancel()
        liveActivityDismissTask = nil

        var targets = Activity<PixelVaultSyncAttributes>.activities
        if let tracked = liveActivity, !targets.contains(where: { $0.id == tracked.id }) {
            targets.append(tracked)
        }
        for target in targets {
            await target.end(nil, dismissalPolicy: .immediate)
            print("[LiveActivity] Dismissed immediately id=\(target.id)")
        }
        liveActivity = nil
        currentSyncCompletedFiles = 0
        currentSyncTotalFiles = 0
        currentSyncUpcomingFilenames = []
        lastLiveActivityUpdateAt = Date()
    }
}
