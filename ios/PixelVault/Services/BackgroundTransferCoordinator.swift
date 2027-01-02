import CryptoKit
import Foundation
import UIKit

struct BackgroundUploadJob: Codable, Sendable {
    let assetId: String
    let photoLibraryAssetId: String
    let transferId: String
    let filename: String
    let mimeType: String
    let byteCount: Int64
    let sha256: String
    let chunkBytes: Int
    let totalChunks: Int
    var uploadedChunks: Set<Int>
    var enqueuedChunks: Set<Int>
    var completeSubmitted: Bool
    var retryCount: Int
    var needsEndpointRefresh: Bool
    let stagingFilePath: String
    let stagingIsSingleChunk: Bool
    var host: String
    var port: Int
    var routeLabel: String
    var allowsCellular: Bool
    var targetFolder: String?
    var updatedAt: Date
    var relayBaseUrl: String? = nil
    var pixelId: String? = nil
}

enum BackgroundTransferEvent: Sendable {
    case chunkProgress(assetId: String, uploadedChunks: Int, totalChunks: Int, filename: String, routeLabel: String)
    case jobCompleted(assetId: String, transferId: String, mediaStoreUri: String, targetFolder: String?, sha256: String, totalChunks: Int)
    case jobCompleteNeedsVerification(assetId: String, transferId: String, sha256: String, host: String, port: Int, relayBaseUrl: String?, pixelId: String?, errorMessage: String)
    case jobFailed(assetId: String, filename: String, errorMessage: String, needsEndpointRefresh: Bool)
    case eventsDrained(activeJobCount: Int, inFlightTaskCount: Int, systemCompletionHandler: (@Sendable () -> Void)?)
}

private struct BackgroundTaskDescriptor: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case chunk
        case complete
    }

    let kind: Kind
    let assetId: String
    let transferId: String
    let chunkIndex: Int?
    let tempFilePath: String?
    let deleteFileOnFinish: Bool
}

/// Manages `URLSessionConfiguration.background` (`nsurlsessiond`) chunk and completion tasks
/// so uploads keep transferring out-of-process after iOS suspends the app.
final class BackgroundTransferCoordinator: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let sessionIdentifier = "com.pixelvault.ios.bgtransfers"
    static let bgProcessingTaskIdentifier = "com.pixelvault.ios.backup"
    static let shared = BackgroundTransferCoordinator()

    private static let maxRollingChunksPerJob = 24
    private static let maxConcurrentChunkTasksPerJob = 3
    private static let maxRetryAttempts = 6
    private static let maxPendingEvents = 128

    private let stateQueue = DispatchQueue(label: "com.pixelvault.ios.bgtransfers.state")
    private let delegateOpQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.pixelvault.ios.bgtransfers.delegate"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private let stagingDirURL: URL
    private let chunksDirURL: URL
    private let jobsFileURL: URL

    private var jobsByAssetId: [String: BackgroundUploadJob] = [:]
    private var responseBuffersByTaskId: [Int: Data] = [:]
    private var pendingSystemCompletionHandler: (@Sendable () -> Void)?
    private var eventSink: (@Sendable (BackgroundTransferEvent) -> Void)?
    private var pendingEvents: [BackgroundTransferEvent] = []
    private var cachedTlsFingerprintHex: String?
    private var cachedRelayHost: String?
    private var backgroundSession: URLSession!

    private override init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let baseDir = appSupport.appendingPathComponent("GaleryBridge", isDirectory: true)
        self.stagingDirURL = baseDir.appendingPathComponent("BgStaging", isDirectory: true)
        self.chunksDirURL = stagingDirURL.appendingPathComponent("chunks", isDirectory: true)
        self.jobsFileURL = stagingDirURL.appendingPathComponent("jobs.json")

        super.init()

        Self.ensureProtectedDirectory(baseDir)
        Self.ensureProtectedDirectory(stagingDirURL)
        Self.ensureProtectedDirectory(chunksDirURL)

        if let data = try? Data(contentsOf: jobsFileURL),
           let decoded = try? JSONDecoder().decode([BackgroundUploadJob].self, from: data) {
            for job in decoded {
                jobsByAssetId[job.assetId] = job
            }
        }
        let storedCreds = KeychainStore.load()
        self.cachedTlsFingerprintHex = storedCreds?.tlsFingerprintHex
        self.cachedRelayHost = storedCreds?.relayBaseUrl.flatMap { URL(string: $0)?.host?.lowercased() }

        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.shouldUseExtendedBackgroundIdleMode = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 7200

        self.backgroundSession = URLSession(configuration: config, delegate: self, delegateQueue: delegateOpQueue)
    }

    /// Deterministic cache file path inside protected staging storage for `assetId`.
    func stagingFileURL(for assetId: String) -> URL {
        let digest = SHA256.hash(data: Data(assetId.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return stagingDirURL.appendingPathComponent("asset_\(hex).bin")
    }

    func setEventSink(_ sink: (@Sendable (BackgroundTransferEvent) -> Void)?) {
        let buffered: [BackgroundTransferEvent] = stateQueue.sync {
            eventSink = sink
            guard sink != nil, !pendingEvents.isEmpty else {
                return []
            }
            let drained = pendingEvents
            pendingEvents.removeAll()
            return drained
        }
        if let sink {
            for event in buffered {
                sink(event)
            }
        }
    }

    private func emitEvent(_ event: BackgroundTransferEvent) {
        let sink: (@Sendable (BackgroundTransferEvent) -> Void)? = stateQueue.sync {
            if let existingSink = eventSink {
                return existingSink
            }
            if pendingEvents.count >= Self.maxPendingEvents {
                pendingEvents.removeFirst(pendingEvents.count - Self.maxPendingEvents + 1)
            }
            pendingEvents.append(event)
            return nil
        }
        sink?(event)
    }

    func updateCachedTlsFingerprint(_ hex: String?, relayBaseUrl: String? = nil) {
        stateQueue.sync {
            cachedTlsFingerprintHex = hex?.lowercased()
            if let relayBaseUrl {
                cachedRelayHost = URL(string: relayBaseUrl)?.host?.lowercased()
            }
        }
    }

    func updateCellularPolicy(_ allowsCellular: Bool) {
        stateQueue.sync {
            var changed = false
            for assetId in Array(jobsByAssetId.keys) {
                if var job = jobsByAssetId[assetId], job.allowsCellular != allowsCellular {
                    job.allowsCellular = allowsCellular
                    job.updatedAt = Date()
                    jobsByAssetId[assetId] = job
                    changed = true
                }
            }
            if changed {
                persistJobsLocked()
            }
        }
    }

    func attachSystemCompletionHandler(_ handler: @escaping @Sendable () -> Void) {
        stateQueue.sync {
            // Re-affirm `backgroundSession` exists so iOS can deliver pending delegate events.
            _ = self.backgroundSession
            pendingSystemCompletionHandler = handler
        }
    }

    func activeAssetIds() -> Set<String> {
        stateQueue.sync {
            Set(jobsByAssetId.keys)
        }
    }

    func jobSnapshot(for assetId: String) -> BackgroundUploadJob? {
        stateQueue.sync {
            jobsByAssetId[assetId]
        }
    }

    func activeJobSummaries() -> [(assetId: String, filename: String, uploadedChunks: Int, totalChunks: Int, routeLabel: String)] {
        stateQueue.sync {
            jobsByAssetId.values
                .sorted { $0.updatedAt < $1.updatedAt }
                .map { ($0.assetId, $0.filename, $0.uploadedChunks.count, $0.totalChunks, $0.routeLabel) }
        }
    }

    func hasJobsNeedingEndpointRefresh() -> Bool {
        stateQueue.sync {
            jobsByAssetId.values.contains(where: \.needsEndpointRefresh)
        }
    }

    /// Reconciles persisted job chunk sets against live tasks currently owned by `nsurlsessiond`.
    func reconcileAndResumeIfNeeded(
        endpointHost: String,
        endpointPort: Int,
        routeLabel: String,
        allowsCellular: Bool,
        relayBaseUrl: String? = nil,
        pixelId: String? = nil,
    ) async -> Int {
        let tasks = await fetchAllSessionTasks()
        return stateQueue.sync {
            if let relayBaseUrl, let h = URL(string: relayBaseUrl)?.host?.lowercased() {
                cachedRelayHost = h
            }
            var activeChunksByAsset: [String: Set<Int>] = [:]
            var activeCompleteAssets: Set<String> = []
            var liveTasksByAsset: [String: [URLSessionTask]] = [:]
            for task in tasks {
                guard task.state == .running || task.state == .suspended else { continue }
                guard let desc = Self.decodeDescriptor(task.taskDescription) else { continue }
                liveTasksByAsset[desc.assetId, default: []].append(task)
                if desc.kind == .chunk, let idx = desc.chunkIndex {
                    activeChunksByAsset[desc.assetId, default: []].insert(idx)
                } else if desc.kind == .complete {
                    activeCompleteAssets.insert(desc.assetId)
                }
            }

            var jobsChanged = false
            for assetId in Array(jobsByAssetId.keys) {
                guard var job = jobsByAssetId[assetId] else { continue }
                let liveChunks = activeChunksByAsset[assetId] ?? []
                let liveComplete = activeCompleteAssets.contains(assetId)

                if job.enqueuedChunks != liveChunks {
                    job.enqueuedChunks = liveChunks
                    jobsChanged = true
                }
                if job.completeSubmitted && !liveComplete && job.uploadedChunks.count < job.totalChunks {
                    job.completeSubmitted = false
                    jobsChanged = true
                }
                let routeOrPolicyChanged = job.host != endpointHost
                    || job.port != endpointPort
                    || job.relayBaseUrl != relayBaseUrl
                    || job.allowsCellular != allowsCellular
                if job.needsEndpointRefresh || routeOrPolicyChanged {
                    if routeOrPolicyChanged {
                        for staleTask in liveTasksByAsset[assetId] ?? [] {
                            staleTask.cancel()
                        }
                        job.enqueuedChunks = []
                        job.completeSubmitted = false
                    }
                    job.host = endpointHost
                    job.port = endpointPort
                    job.routeLabel = routeLabel
                    job.relayBaseUrl = relayBaseUrl
                    if let pixelId, !pixelId.isEmpty {
                        job.pixelId = pixelId
                    }
                    job.allowsCellular = allowsCellular
                    if job.needsEndpointRefresh {
                        job.retryCount = 0
                    }
                    job.needsEndpointRefresh = false
                    jobsChanged = true
                }
                if job.completeSubmitted && !liveComplete && job.uploadedChunks.count >= job.totalChunks {
                    job.completeSubmitted = false
                    jobsChanged = true
                }

                jobsByAssetId[assetId] = job
                if job.uploadedChunks.count >= job.totalChunks {
                    if !job.completeSubmitted {
                        submitCompleteTaskLocked(&job)
                        jobsByAssetId[assetId] = job
                        jobsChanged = true
                    }
                } else if !FileManager.default.fileExists(atPath: job.stagingFilePath) {
                    jobsByAssetId.removeValue(forKey: assetId)
                    cleanupChunkFilesLocked(forTransferId: job.transferId)
                    jobsChanged = true
                } else {
                    if enqueueRollingChunksLocked(&job) > 0 {
                        jobsByAssetId[assetId] = job
                        jobsChanged = true
                    }
                }
            }

            if jobsChanged {
                persistJobsLocked()
            }
            return jobsByAssetId.count
        }
    }

    /// Registers (or updates) an exported transfer and immediately schedules chunk/complete tasks into `nsurlsessiond`.
    @discardableResult
    func enqueueOrAdoptTransfer(
        assetId: String,
        photoLibraryAssetId: String,
        transferId: String,
        filename: String,
        mimeType: String,
        byteCount: Int64,
        sha256: String,
        chunkBytes: Int,
        totalChunks: Int,
        uploadedChunkIndices: Set<Int>,
        stagingFileURL: URL,
        host: String,
        port: Int,
        routeLabel: String,
        allowsCellular: Bool,
        targetFolder: String?,
        relayBaseUrl: String? = nil,
        pixelId: String? = nil,
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: stagingFileURL.path) else {
            return false
        }
        Self.applyFileProtection(stagingFileURL)

        return stateQueue.sync {
            if let relayBaseUrl, let h = URL(string: relayBaseUrl)?.host?.lowercased() {
                cachedRelayHost = h
            }
            if var existing = jobsByAssetId[assetId], existing.transferId == transferId {
                existing.uploadedChunks.formUnion(uploadedChunkIndices)
                existing.host = host
                existing.port = port
                existing.routeLabel = routeLabel
                existing.relayBaseUrl = relayBaseUrl
                if let pixelId, !pixelId.isEmpty {
                    existing.pixelId = pixelId
                }
                existing.allowsCellular = allowsCellular
                existing.needsEndpointRefresh = false
                existing.updatedAt = Date()
                if existing.uploadedChunks.count >= existing.totalChunks {
                    Self.removeFileQuietly(atPath: existing.stagingFilePath)
                    if !existing.completeSubmitted {
                        submitCompleteTaskLocked(&existing)
                    }
                } else {
                    _ = enqueueRollingChunksLocked(&existing)
                }
                jobsByAssetId[assetId] = existing
                persistJobsLocked()
                return true
            }

            var job = BackgroundUploadJob(
                assetId: assetId,
                photoLibraryAssetId: photoLibraryAssetId,
                transferId: transferId,
                filename: filename,
                mimeType: mimeType,
                byteCount: byteCount,
                sha256: sha256,
                chunkBytes: max(chunkBytes, 1),
                totalChunks: totalChunks,
                uploadedChunks: uploadedChunkIndices,
                enqueuedChunks: [],
                completeSubmitted: false,
                retryCount: 0,
                needsEndpointRefresh: false,
                stagingFilePath: stagingFileURL.path,
                stagingIsSingleChunk: totalChunks == 1,
                host: host,
                port: port,
                routeLabel: routeLabel,
                allowsCellular: allowsCellular,
                targetFolder: targetFolder,
                updatedAt: Date(),
                relayBaseUrl: relayBaseUrl,
                pixelId: pixelId,
            )

            if totalChunks == 0 || job.uploadedChunks.count >= totalChunks {
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                submitCompleteTaskLocked(&job)
            } else {
                _ = enqueueRollingChunksLocked(&job)
            }

            jobsByAssetId[assetId] = job
            persistJobsLocked()
            return true
        }
    }

    func removeJob(assetId: String, clearVerificationError: Bool = false) {
        _ = clearVerificationError
        backgroundSession.getAllTasks { tasks in
            for task in tasks {
                if let desc = Self.decodeDescriptor(task.taskDescription), desc.assetId == assetId {
                    task.cancel()
                }
            }
        }
        stateQueue.sync {
            if let removed = jobsByAssetId.removeValue(forKey: assetId) {
                Self.removeFileQuietly(atPath: removed.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: removed.transferId)
                persistJobsLocked()
            }
        }
    }

    func cancelAllJobs() {
        backgroundSession.getAllTasks { tasks in
            for task in tasks {
                task.cancel()
            }
        }

        stateQueue.sync {
            for job in jobsByAssetId.values {
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: job.transferId)
            }
            jobsByAssetId.removeAll()
            responseBuffersByTaskId.removeAll()
            cachedTlsFingerprintHex = nil
            cachedRelayHost = nil
            persistJobsLocked()
        }
        cleanupOrphanStagingFiles()
    }

    func cleanupOrphanStagingFiles() {
        let protectedPaths: Set<String> = stateQueue.sync {
            Set(jobsByAssetId.values.map(\.stagingFilePath))
        }
        let fm = FileManager.default
        if let stagingEntries = try? fm.contentsOfDirectory(at: stagingDirURL, includingPropertiesForKeys: nil) {
            for url in stagingEntries where url.lastPathComponent != "jobs.json" && url.lastPathComponent != "chunks" {
                if !protectedPaths.contains(url.path) {
                    try? fm.removeItem(at: url)
                }
            }
        }
        let activeTransfers: Set<String> = stateQueue.sync {
            Set(jobsByAssetId.values.map(\.transferId))
        }
        if let chunkEntries = try? fm.contentsOfDirectory(at: chunksDirURL, includingPropertiesForKeys: nil) {
            for url in chunkEntries {
                let name = url.lastPathComponent
                let belongsToActive = activeTransfers.contains { name.contains($0) }
                if !belongsToActive {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    func stagedDiskBytes() -> Int64 {
        stateQueue.sync {
            jobsByAssetId.values.reduce(0) { $0 + $1.byteCount }
        }
    }

    // MARK: - URLSessionDelegate / URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let challengeHost = challenge.protectionSpace.host.lowercased()
        let (expected, isRelayHost): (String?, Bool) = stateQueue.sync {
            let stored = KeychainStore.load()
            let fp: String?
            if let cached = cachedTlsFingerprintHex, !cached.isEmpty {
                fp = cached
            } else {
                cachedTlsFingerprintHex = stored?.tlsFingerprintHex
                fp = cachedTlsFingerprintHex
            }
            if cachedRelayHost == nil, let relayStr = stored?.relayBaseUrl {
                cachedRelayHost = URL(string: relayStr)?.host?.lowercased()
            }
            let matchesCached = cachedRelayHost == challengeHost
            let matchesJob = jobsByAssetId.values.contains {
                guard let r = $0.relayBaseUrl, let h = URL(string: r)?.host?.lowercased() else { return false }
                return h == challengeHost
            }
            return (fp, matchesCached || matchesJob)
        }
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust && isRelayHost {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        PinnedTlsSession.evaluateServerTrust(
            challenge: challenge,
            expectedFingerprintHex: expected,
            trustOnFirstPairing: false,
            completionHandler: completionHandler,
        )
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateQueue.sync {
            var existing = responseBuffersByTaskId[dataTask.taskIdentifier] ?? Data()
            existing.append(data)
            responseBuffersByTaskId[dataTask.taskIdentifier] = existing
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let responseData = stateQueue.sync {
            responseBuffersByTaskId.removeValue(forKey: task.taskIdentifier) ?? Data()
        }

        guard let descriptor = Self.decodeDescriptor(task.taskDescription) else {
            return
        }

        if descriptor.deleteFileOnFinish, let path = descriptor.tempFilePath {
            Self.removeFileQuietly(atPath: path)
        }

        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode

        switch descriptor.kind {
        case .chunk:
            handleChunkTaskCompletion(descriptor: descriptor, httpStatus: httpStatus, responseData: responseData, error: error)
        case .complete:
            handleCompleteTaskCompletion(descriptor: descriptor, httpStatus: httpStatus, responseData: responseData, error: error)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            let inFlightCount = tasks.filter { $0.state == .running || $0.state == .suspended }.count
            let payload: (Int, (@Sendable () -> Void)?, (@Sendable (BackgroundTransferEvent) -> Void)?) = self.stateQueue.sync {
                let handler = self.pendingSystemCompletionHandler
                self.pendingSystemCompletionHandler = nil
                return (self.jobsByAssetId.count, handler, self.eventSink)
            }
            if let sink = payload.2 {
                sink(
                    .eventsDrained(
                        activeJobCount: payload.0,
                        inFlightTaskCount: inFlightCount,
                        systemCompletionHandler: payload.1,
                    )
                )
            } else if let handler = payload.1 {
                DispatchQueue.main.async {
                    handler()
                }
            }
        }
    }

    // MARK: - Internal Task Handlers

    private func handleChunkTaskCompletion(
        descriptor: BackgroundTaskDescriptor,
        httpStatus: Int?,
        responseData: Data,
        error: Error?,
    ) {
        let resultEvent: BackgroundTransferEvent? = stateQueue.sync {
            guard var job = jobsByAssetId[descriptor.assetId],
                  job.transferId == descriptor.transferId else {
                return nil
            }
            if let idx = descriptor.chunkIndex {
                job.enqueuedChunks.remove(idx)
            }

            if error == nil, let status = httpStatus, (200...299).contains(status), let idx = descriptor.chunkIndex {
                job.uploadedChunks.insert(idx)
                job.retryCount = 0
                job.updatedAt = Date()

                if job.uploadedChunks.count >= job.totalChunks {
                    Self.removeFileQuietly(atPath: job.stagingFilePath)
                    cleanupChunkFilesLocked(forTransferId: job.transferId)

                    // Fast path: 1-roundtrip X-PixelVault-Complete response already verified & committed on Pixel.
                    if let completeResp = try? JSONDecoder().decode(CompleteTransferResponse.self, from: responseData),
                       completeResp.sha256.lowercased() == job.sha256.lowercased() {
                        jobsByAssetId.removeValue(forKey: descriptor.assetId)
                        persistJobsLocked()
                        return .jobCompleted(
                            assetId: job.assetId,
                            transferId: job.transferId,
                            mediaStoreUri: completeResp.mediaStoreUri,
                            targetFolder: completeResp.targetFolder ?? job.targetFolder,
                            sha256: completeResp.sha256,
                            totalChunks: job.totalChunks,
                        )
                    }

                    if !job.completeSubmitted {
                        submitCompleteTaskLocked(&job)
                    }
                } else if job.enqueuedChunks.count <= Self.maxRollingChunksPerJob / 2 {
                    _ = enqueueRollingChunksLocked(&job)
                }

                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return .chunkProgress(
                    assetId: job.assetId,
                    uploadedChunks: job.uploadedChunks.count,
                    totalChunks: job.totalChunks,
                    filename: job.filename,
                    routeLabel: job.routeLabel,
                )
            }

            if httpStatus == 409 {
                // Server already moved transfer beyond RECEIVING; finalize/verify via /complete or GET status.
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: job.transferId)
                if !job.completeSubmitted {
                    submitCompleteTaskLocked(&job)
                }
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return nil
            }

            if httpStatus == 429 {
                let bodyText = String(data: responseData, encoding: .utf8) ?? ""
                if bodyText.contains("monthly_quota_exceeded") {
                    jobsByAssetId.removeValue(forKey: descriptor.assetId)
                    Self.removeFileQuietly(atPath: job.stagingFilePath)
                    cleanupChunkFilesLocked(forTransferId: job.transferId)
                    persistJobsLocked()
                    return .jobFailed(
                        assetId: job.assetId,
                        filename: job.filename,
                        errorMessage: L10n.t(
                            "Límite mensual de 45 GB alcanzado. Conecta por Wi-Fi local o Tailscale para transferir sin cuota mensual.",
                            "Monthly 45 GB limit reached. Connect via local Wi-Fi or Tailscale to transfer without a monthly cap.",
                        ),
                        needsEndpointRefresh: false,
                    )
                }
                // HTTP 429 too_many_streams is transient backpressure on the Relay — retry with backoff below.
            }

            if let nsErr = error as NSError?, nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled {
                // Cancelled explicitly (e.g. pause or route handoff) — don't treat as failure.
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return nil
            }

            job.retryCount += 1
            job.updatedAt = Date()
            let errMsg = Self.describeTransferError(error: error, httpStatus: httpStatus, responseData: responseData)

            if job.stagingIsSingleChunk && descriptor.chunkIndex == 0 && job.retryCount < Self.maxRetryAttempts && Self.isCompleteVerificationCandidate(error: error, httpStatus: httpStatus) {
                job.needsEndpointRefresh = Self.isRouteError(error)
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return .jobCompleteNeedsVerification(
                    assetId: job.assetId,
                    transferId: job.transferId,
                    sha256: job.sha256,
                    host: job.host,
                    port: job.port,
                    relayBaseUrl: job.relayBaseUrl,
                    pixelId: job.pixelId,
                    errorMessage: errMsg,
                )
            }

            let isGatewayError = httpStatus == 502 || httpStatus == 503 || httpStatus == 504
            let isNetworkUnreachable = Self.isRouteError(error) || isGatewayError

            if isNetworkUnreachable && job.retryCount < Self.maxRetryAttempts {
                job.needsEndpointRefresh = true
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return .jobFailed(
                    assetId: job.assetId,
                    filename: job.filename,
                    errorMessage: errMsg,
                    needsEndpointRefresh: true,
                )
            } else if job.retryCount >= Self.maxRetryAttempts {
                jobsByAssetId.removeValue(forKey: descriptor.assetId)
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: job.transferId)
                persistJobsLocked()
                return .jobFailed(
                    assetId: job.assetId,
                    filename: job.filename,
                    errorMessage: errMsg,
                    needsEndpointRefresh: false,
                )
            }

            if let idx = descriptor.chunkIndex, job.enqueuedChunks.count < Self.maxRollingChunksPerJob {
                let isTransientGateway = httpStatus == 429 || httpStatus == 502 || httpStatus == 503 || httpStatus == 504
                let backoffSeconds: TimeInterval = isTransientGateway
                    ? min(60.0, pow(2.0, Double(job.retryCount)) * 3.0)
                    : min(30.0, Double(job.retryCount) * 3.0)
                _ = enqueueChunkLocked(&job, chunkIndex: idx, delaySeconds: backoffSeconds)
            }
            jobsByAssetId[descriptor.assetId] = job
            persistJobsLocked()
            return nil
        }

        if let resultEvent {
            emitEvent(resultEvent)
        }
    }

    private func handleCompleteTaskCompletion(
        descriptor: BackgroundTaskDescriptor,
        httpStatus: Int?,
        responseData: Data,
        error: Error?,
    ) {
        let outcome: BackgroundTransferEvent? = stateQueue.sync {
            guard var job = jobsByAssetId[descriptor.assetId],
                  job.transferId == descriptor.transferId else {
                return nil
            }
            job.completeSubmitted = false

            if error == nil, let status = httpStatus, (200...299).contains(status),
               let completeResp = try? JSONDecoder().decode(CompleteTransferResponse.self, from: responseData) {
                guard completeResp.sha256.lowercased() == job.sha256.lowercased() else {
                    jobsByAssetId.removeValue(forKey: descriptor.assetId)
                    Self.removeFileQuietly(atPath: job.stagingFilePath)
                    cleanupChunkFilesLocked(forTransferId: job.transferId)
                    persistJobsLocked()
                    return .jobFailed(
                        assetId: job.assetId,
                        filename: job.filename,
                        errorMessage: "El hash SHA-256 verificado en receptor no coincide.",
                        needsEndpointRefresh: false,
                    )
                }

                jobsByAssetId.removeValue(forKey: descriptor.assetId)
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: job.transferId)
                persistJobsLocked()
                return .jobCompleted(
                    assetId: job.assetId,
                    transferId: job.transferId,
                    mediaStoreUri: completeResp.mediaStoreUri,
                    targetFolder: completeResp.targetFolder ?? job.targetFolder,
                    sha256: completeResp.sha256,
                    totalChunks: job.totalChunks,
                )
            }

            if let nsErr = error as NSError?, nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorCancelled {
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return nil
            }

            if httpStatus == 429 {
                let bodyText = String(data: responseData, encoding: .utf8) ?? ""
                if bodyText.contains("monthly_quota_exceeded") {
                    jobsByAssetId.removeValue(forKey: descriptor.assetId)
                    Self.removeFileQuietly(atPath: job.stagingFilePath)
                    cleanupChunkFilesLocked(forTransferId: job.transferId)
                    persistJobsLocked()
                    return .jobFailed(
                        assetId: job.assetId,
                        filename: job.filename,
                        errorMessage: L10n.t(
                            "Límite mensual de 45 GB alcanzado. Conecta por Wi-Fi local o Tailscale para transferir sin cuota mensual.",
                            "Monthly 45 GB limit reached. Connect via local Wi-Fi or Tailscale to transfer without a monthly cap.",
                        ),
                        needsEndpointRefresh: false,
                    )
                }
                job.retryCount += 1
                job.updatedAt = Date()
                if job.retryCount < Self.maxRetryAttempts {
                    submitCompleteTaskLocked(&job, delaySeconds: min(60.0, pow(2.0, Double(job.retryCount)) * 3.0))
                    jobsByAssetId[descriptor.assetId] = job
                    persistJobsLocked()
                    return nil
                }
                let errMsg = Self.describeTransferError(error: error, httpStatus: httpStatus, responseData: responseData)
                jobsByAssetId.removeValue(forKey: descriptor.assetId)
                Self.removeFileQuietly(atPath: job.stagingFilePath)
                cleanupChunkFilesLocked(forTransferId: job.transferId)
                persistJobsLocked()
                return .jobFailed(
                    assetId: job.assetId,
                    filename: job.filename,
                    errorMessage: errMsg,
                    needsEndpointRefresh: false,
                )
            }

            let errMsg = Self.describeTransferError(error: error, httpStatus: httpStatus, responseData: responseData)
            job.retryCount += 1
            job.updatedAt = Date()
            if job.retryCount < Self.maxRetryAttempts && Self.isCompleteVerificationCandidate(error: error, httpStatus: httpStatus) {
                job.needsEndpointRefresh = true
                jobsByAssetId[descriptor.assetId] = job
                persistJobsLocked()
                return .jobCompleteNeedsVerification(
                    assetId: job.assetId,
                    transferId: job.transferId,
                    sha256: job.sha256,
                    host: job.host,
                    port: job.port,
                    relayBaseUrl: job.relayBaseUrl,
                    pixelId: job.pixelId,
                    errorMessage: errMsg,
                )
            }

            jobsByAssetId.removeValue(forKey: descriptor.assetId)
            Self.removeFileQuietly(atPath: job.stagingFilePath)
            cleanupChunkFilesLocked(forTransferId: job.transferId)
            persistJobsLocked()
            return .jobFailed(
                assetId: job.assetId,
                filename: job.filename,
                errorMessage: errMsg,
                needsEndpointRefresh: false,
            )
        }

        if let outcome {
            emitEvent(outcome)
        }
    }

    @discardableResult
    private func enqueueRollingChunksLocked(_ job: inout BackgroundUploadJob) -> Int {
        guard let token = KeychainStore.load()?.accessToken else { return 0 }
        guard job.enqueuedChunks.count < Self.maxRollingChunksPerJob else { return 0 }

        var newlySubmitted = 0
        for idx in 0..<job.totalChunks {
            if job.enqueuedChunks.count >= Self.maxRollingChunksPerJob { break }
            if job.uploadedChunks.contains(idx) || job.enqueuedChunks.contains(idx) { continue }
            if enqueueChunkLocked(&job, chunkIndex: idx, token: token) {
                newlySubmitted += 1
            } else {
                break
            }
        }
        return newlySubmitted
    }

    @discardableResult
    private func enqueueChunkLocked(
        _ job: inout BackgroundUploadJob,
        chunkIndex: Int,
        token: String? = nil,
        delaySeconds: TimeInterval = 0,
    ) -> Bool {
        let creds = KeychainStore.load()
        guard let bearerToken = token ?? creds?.accessToken else { return false }
        let resolvedPixelId = job.pixelId ?? creds?.pixelId
        guard let url = Self.makeURL(
            host: job.host,
            port: job.port,
            path: "/v1/transfers/\(job.transferId)/chunks/\(chunkIndex)",
            relayBaseUrl: job.relayBaseUrl,
            pixelId: resolvedPixelId,
        ) else {
            return false
        }

        let stagingURL = URL(fileURLWithPath: job.stagingFilePath)
        guard FileManager.default.fileExists(atPath: stagingURL.path) else {
            return false
        }

        let fileForUpload: URL
        let deleteAfterTask: Bool
        let contentLength: Int
        let isRelay = !(job.relayBaseUrl?.isEmpty ?? true)
        let offset = UInt64(chunkIndex) * UInt64(job.chunkBytes)
        let remaining = max(Int64(0), job.byteCount - Int64(offset))
        let expectedLen = Int(min(Int64(job.chunkBytes), remaining))

        if isRelay {
            guard let e2eeKeyHex = creds?.e2eeKeyHex, !e2eeKeyHex.isEmpty else {
                return false
            }
            let encChunkURL = chunksDirURL.appendingPathComponent("\(job.transferId)_\(chunkIndex).enc.part")
            guard let encLen = Self.materializeEncryptedSlice(
                from: stagingURL,
                offset: offset,
                length: expectedLen,
                keyHex: e2eeKeyHex,
                transferId: job.transferId,
                chunkIndex: chunkIndex,
                to: encChunkURL,
            ) else {
                return false
            }
            Self.applyFileProtection(encChunkURL)
            fileForUpload = encChunkURL
            deleteAfterTask = true
            contentLength = encLen
        } else if job.stagingIsSingleChunk && chunkIndex == 0 {
            fileForUpload = stagingURL
            deleteAfterTask = false
            contentLength = expectedLen
        } else {
            let chunkURL = chunksDirURL.appendingPathComponent("\(job.transferId)_\(chunkIndex).part")
            if !FileManager.default.fileExists(atPath: chunkURL.path) {
                guard Self.materializeSlice(from: stagingURL, offset: offset, length: expectedLen, to: chunkURL) else {
                    return false
                }
            }
            Self.applyFileProtection(chunkURL)
            fileForUpload = chunkURL
            deleteAfterTask = true
            contentLength = expectedLen
        }

        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.allowsCellularAccess = job.allowsCellular
        req.allowsExpensiveNetworkAccess = job.allowsCellular
        req.allowsConstrainedNetworkAccess = job.allowsCellular
        let isSingleChunkComplete = job.stagingIsSingleChunk && chunkIndex == 0
        req.timeoutInterval = isSingleChunkComplete
            ? max(180.0, min(1500.0, Double(job.byteCount) / 2_000_000.0 + 120.0))
            : 180
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue("\(contentLength)", forHTTPHeaderField: "Content-Length")
        if isRelay {
            req.setValue("1", forHTTPHeaderField: "X-PixelVault-E2EE")
        }
        if isSingleChunkComplete {
            req.setValue("1", forHTTPHeaderField: "X-PixelVault-Complete")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
        }

        let descriptor = BackgroundTaskDescriptor(
            kind: .chunk,
            assetId: job.assetId,
            transferId: job.transferId,
            chunkIndex: chunkIndex,
            tempFilePath: fileForUpload.path,
            deleteFileOnFinish: deleteAfterTask,
        )
        let task = backgroundSession.uploadTask(with: req, fromFile: fileForUpload)
        task.taskDescription = Self.encodeDescriptor(descriptor)
        if delaySeconds > 0 {
            task.earliestBeginDate = Date().addingTimeInterval(delaySeconds)
        }
        job.enqueuedChunks.insert(chunkIndex)
        job.updatedAt = Date()
        task.resume()
        return true
    }

    private func submitCompleteTaskLocked(_ job: inout BackgroundUploadJob, delaySeconds: TimeInterval = 0) {
        let creds = KeychainStore.load()
        guard let token = creds?.accessToken else { return }
        let resolvedPixelId = job.pixelId ?? creds?.pixelId
        guard let url = Self.makeURL(
            host: job.host,
            port: job.port,
            path: "/v1/transfers/\(job.transferId)/complete",
            relayBaseUrl: job.relayBaseUrl,
            pixelId: resolvedPixelId,
        ) else {
            return
        }

        let completeFileURL = chunksDirURL.appendingPathComponent("complete_\(job.transferId).json")
        let emptyBody = Data("{}".utf8)
        try? emptyBody.write(
            to: completeFileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.allowsCellularAccess = job.allowsCellular
        req.allowsExpensiveNetworkAccess = job.allowsCellular
        req.allowsConstrainedNetworkAccess = job.allowsCellular
        req.timeoutInterval = max(180.0, min(1500.0, Double(job.byteCount) / 2_000_000.0 + 120.0))
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("\(emptyBody.count)", forHTTPHeaderField: "Content-Length")

        let descriptor = BackgroundTaskDescriptor(
            kind: .complete,
            assetId: job.assetId,
            transferId: job.transferId,
            chunkIndex: nil,
            tempFilePath: completeFileURL.path,
            deleteFileOnFinish: true,
        )
        let task = backgroundSession.uploadTask(with: req, fromFile: completeFileURL)
        task.taskDescription = Self.encodeDescriptor(descriptor)
        if delaySeconds > 0 {
            task.earliestBeginDate = Date().addingTimeInterval(delaySeconds)
        }
        job.completeSubmitted = true
        job.updatedAt = Date()
        task.resume()
    }

    private func persistJobsLocked() {
        let list = Array(jobsByAssetId.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(
            to: jobsFileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
        )
    }

    private func cleanupChunkFilesLocked(forTransferId transferId: String) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: chunksDirURL, includingPropertiesForKeys: nil) else { return }
        for url in files where url.lastPathComponent.contains(transferId) {
            try? fm.removeItem(at: url)
        }
    }

    private func fetchAllSessionTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            backgroundSession.getAllTasks { tasks in
                continuation.resume(returning: tasks)
            }
        }
    }

    // MARK: - Helpers

    private static func loadAllowsCellularPreference() -> Bool {
        let key = "pixelvault.allow_cellular_sync"
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    private static func ensureProtectedDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        )
        applyFileProtection(url)
    }

    private static func applyFileProtection(_ url: URL) {
        try? (url as NSURL).setResourceValue(
            URLFileProtection.completeUntilFirstUserAuthentication,
            forKey: .fileProtectionKey,
        )
    }

    private static func removeFileQuietly(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    private static func materializeSlice(from sourceURL: URL, offset: UInt64, length: Int, to destURL: URL) -> Bool {
        do {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            try reader.seek(toOffset: offset)
            let data = try reader.read(upToCount: length) ?? Data()
            guard data.count == length else { return false }
            try data.write(
                to: destURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
            )
            return true
        } catch {
            return false
        }
    }

    private static func materializeEncryptedSlice(
        from sourceURL: URL,
        offset: UInt64,
        length: Int,
        keyHex: String,
        transferId: String,
        chunkIndex: Int,
        to destURL: URL,
    ) -> Int? {
        do {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            try reader.seek(toOffset: offset)
            let plain = try reader.read(upToCount: length) ?? Data()
            guard plain.count == length else { return nil }
            let encrypted = try E2eeCrypto.encryptChunk(
                keyHex: keyHex,
                transferId: transferId,
                chunkIndex: chunkIndex,
                plaintext: plain,
            )
            try encrypted.write(
                to: destURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication],
            )
            return encrypted.count
        } catch {
            return nil
        }
    }

    private static func makeURL(
        host: String,
        port: Int,
        path: String,
        relayBaseUrl: String? = nil,
        pixelId: String? = nil,
    ) -> URL? {
        if let relay = relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !relay.isEmpty,
           let pid = pixelId,
           !pid.isEmpty {
            let base = relay.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return URL(string: "\(base)/r/\(pid)\(path)")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        components.path = path
        return components.url
    }

    private static func encodeDescriptor(_ descriptor: BackgroundTaskDescriptor) -> String? {
        guard let data = try? JSONEncoder().encode(descriptor) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeDescriptor(_ raw: String?) -> BackgroundTaskDescriptor? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(BackgroundTaskDescriptor.self, from: data)
    }

    private static func isRouteError(_ error: Error?) -> Bool {
        guard let err = error as? URLError else { return false }
        switch err.code {
        case .timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func isCompleteVerificationCandidate(error: Error?, httpStatus: Int?) -> Bool {
        if isRouteError(error) { return true }
        if let status = httpStatus, status >= 500 || status == 409 { return true }
        return false
    }

    private static func describeTransferError(error: Error?, httpStatus: Int?, responseData: Data) -> String {
        if let serverMsg = (try? JSONDecoder().decode(ServerErrorResponse.self, from: responseData))?.error, !serverMsg.isEmpty {
            return serverMsg
        }
        if let httpStatus, !(200...299).contains(httpStatus) {
            return "HTTP \(httpStatus)"
        }
        if let error {
            return error.localizedDescription
        }
        return "Error de transferencia en segundo plano."
    }
}
