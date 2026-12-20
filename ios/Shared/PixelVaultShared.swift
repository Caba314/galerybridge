import ActivityKit
import AppIntents
import Foundation
import Security

public enum L10n {
    public static var isSpanish: Bool {
        let code = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return code.hasPrefix("es")
    }

    public static func t(_ es: String, _ en: String) -> String {
        isSpanish ? es : en
    }
}

public struct PixelVaultSyncAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var statusTitle: String
        public var currentFilename: String
        public var upcomingFilenames: [String]
        public var completedFiles: Int
        public var totalFiles: Int
        public var currentFileChunksDone: Int
        public var currentFileTotalChunks: Int
        public var overallProgress: Double
        public var routeLabel: String
        public var isFinished: Bool
        public var errorMessage: String?

        public init(
            statusTitle: String,
            currentFilename: String,
            upcomingFilenames: [String],
            completedFiles: Int,
            totalFiles: Int,
            currentFileChunksDone: Int,
            currentFileTotalChunks: Int,
            overallProgress: Double,
            routeLabel: String,
            isFinished: Bool,
            errorMessage: String? = nil
        ) {
            self.statusTitle = statusTitle
            self.currentFilename = currentFilename
            self.upcomingFilenames = Array(upcomingFilenames.prefix(4))
            self.completedFiles = completedFiles
            self.totalFiles = totalFiles
            self.currentFileChunksDone = currentFileChunksDone
            self.currentFileTotalChunks = currentFileTotalChunks
            self.overallProgress = min(1.0, max(0.0, overallProgress))
            self.routeLabel = routeLabel
            self.isFinished = isFinished
            self.errorMessage = errorMessage
        }
    }

    public var deviceName: String

    public init(deviceName: String) {
        self.deviceName = deviceName
    }
}

public struct WidgetSyncSnapshot: Codable, Equatable {
    public var pendingCount: Int
    public var completedCount: Int
    public var lastFilename: String?
    public var isSyncing: Bool
    public var statusText: String
    public var updatedAt: Date
    public var isProPlanActive: Bool
    public var isPaired: Bool

    public init(
        pendingCount: Int,
        completedCount: Int,
        lastFilename: String?,
        isSyncing: Bool,
        statusText: String,
        updatedAt: Date = Date(),
        isProPlanActive: Bool = false,
        isPaired: Bool = false
    ) {
        self.pendingCount = pendingCount
        self.completedCount = completedCount
        self.lastFilename = lastFilename
        self.isSyncing = isSyncing
        self.statusText = statusText
        self.updatedAt = updatedAt
        self.isProPlanActive = isProPlanActive
        self.isPaired = isPaired
    }

    private enum CodingKeys: String, CodingKey {
        case pendingCount
        case completedCount
        case lastFilename
        case isSyncing
        case statusText
        case updatedAt
        case isProPlanActive
        case isPaired
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.pendingCount = try container.decode(Int.self, forKey: .pendingCount)
        self.completedCount = try container.decode(Int.self, forKey: .completedCount)
        self.lastFilename = try container.decodeIfPresent(String.self, forKey: .lastFilename)
        self.isSyncing = try container.decode(Bool.self, forKey: .isSyncing)
        self.statusText = try container.decode(String.self, forKey: .statusText)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.isProPlanActive = try container.decodeIfPresent(Bool.self, forKey: .isProPlanActive) ?? false
        self.isPaired = try container.decodeIfPresent(Bool.self, forKey: .isPaired) ?? false
    }

    public static let placeholder = WidgetSyncSnapshot(
        pendingCount: 12,
        completedCount: 148,
        lastFilename: "IMG_5014.HEIC",
        isSyncing: false,
        statusText: "Listo para enviar a tu galería",
        isProPlanActive: false,
        isPaired: false
    )
}

public enum WidgetSnapshotStore {
    private static let service = "com.pixelvault.ios.widget-snapshot"
    private static let account = "latest"
    private static let triggerAccount = "pending_trigger"
    private static let sharedSuffix = "com.pixelvault.ios.shared"

    private static var accessGroup: String? {
        guard let prefix = Bundle.main.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
              !prefix.isEmpty,
              !prefix.contains("$(") else {
            return nil
        }
        return "\(prefix)\(sharedSuffix)"
    }

    public static func save(_ snapshot: WidgetSyncSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        if !saveInternal(data, account: account, accessGroup: accessGroup), accessGroup != nil {
            _ = saveInternal(data, account: account, accessGroup: nil)
        }
    }

    public static func load() -> WidgetSyncSnapshot? {
        if let group = accessGroup,
           let data = loadDataInternal(account: account, accessGroup: group),
           let snapshot = try? JSONDecoder().decode(WidgetSyncSnapshot.self, from: data) {
            return snapshot
        }
        guard let data = loadDataInternal(account: account, accessGroup: nil) else { return nil }
        return try? JSONDecoder().decode(WidgetSyncSnapshot.self, from: data)
    }

    public static func markPendingWidgetTrigger() {
        let now = Date().timeIntervalSince1970
        guard let data = try? JSONEncoder().encode(now) else { return }
        if !saveInternal(data, account: triggerAccount, accessGroup: accessGroup), accessGroup != nil {
            _ = saveInternal(data, account: triggerAccount, accessGroup: nil)
        }
    }

    public static func consumePendingWidgetTrigger(maxAgeSeconds: TimeInterval = 20) -> Bool {
        let data = accessGroup.flatMap { loadDataInternal(account: triggerAccount, accessGroup: $0) }
            ?? loadDataInternal(account: triggerAccount, accessGroup: nil)
        deleteInternal(account: triggerAccount, accessGroup: accessGroup)
        deleteInternal(account: triggerAccount, accessGroup: nil)
        guard let data, let timestamp = try? JSONDecoder().decode(TimeInterval.self, from: data) else {
            return false
        }
        return Date().timeIntervalSince1970 - timestamp <= maxAgeSeconds
    }

    private static func saveInternal(_ data: Data, account: String, accessGroup: String?) -> Bool {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    private static func deleteInternal(account: String, accessGroup: String?) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(query as CFDictionary)
    }

    private static func loadDataInternal(account: String, accessGroup: String?) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return data
    }
}

@MainActor
public final class BackupTriggerBridge {
    public static let shared = BackupTriggerBridge()

    private var pendingWidgetTrigger = false
    private var pendingSilentTrigger = false
    private var handler: (@MainActor () async -> Void)?
    private var backgroundHandler: (@MainActor () async -> Void)?
    private var pendingSilentContinuations: [UUID: CheckedContinuation<(@MainActor () async -> Void)?, Never>] = [:]

    private init() {}

    public func requestBackup() {
        if let handler {
            pendingWidgetTrigger = false
            _ = WidgetSnapshotStore.consumePendingWidgetTrigger()
            Task { @MainActor in
                await handler()
            }
        } else {
            pendingWidgetTrigger = true
        }
    }

    public func requestSilentBackgroundBackup() async {
        if let backgroundHandler {
            pendingSilentTrigger = false
            await backgroundHandler()
            return
        }

        pendingSilentTrigger = true
        let resolvedHandler: (@MainActor () async -> Void)? = await withCheckedContinuation { continuation in
            let token = UUID()
            pendingSilentContinuations[token] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                if let pending = self.pendingSilentContinuations.removeValue(forKey: token) {
                    pending.resume(returning: self.backgroundHandler)
                }
            }
        }

        if let resolvedHandler {
            pendingSilentTrigger = false
            await resolvedHandler()
        }
    }

    public func registerHandler(_ handler: @escaping @MainActor () async -> Void) {
        self.handler = handler
        if pendingWidgetTrigger {
            pendingWidgetTrigger = false
            _ = WidgetSnapshotStore.consumePendingWidgetTrigger()
            Task { @MainActor in
                await handler()
            }
        }
    }

    public func registerBackgroundHandler(_ handler: @escaping @MainActor () async -> Void) {
        self.backgroundHandler = handler
        if !pendingSilentContinuations.isEmpty {
            pendingSilentTrigger = false
            let waiters = Array(pendingSilentContinuations.values)
            pendingSilentContinuations.removeAll()
            for continuation in waiters {
                continuation.resume(returning: handler)
            }
        } else if pendingSilentTrigger {
            pendingSilentTrigger = false
            Task { @MainActor in
                await handler()
            }
        }
    }
}

public struct SendToGooglePhotosIntent: AppIntent {
    public static var title: LocalizedStringResource = "Respaldar galería"
    public static var description = IntentDescription(
        "Envía tus fotos y videos al receptor y abre una Live Activity con el avance por archivo."
    )
    public static var openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        WidgetSnapshotStore.markPendingWidgetTrigger()
        await MainActor.run {
            BackupTriggerBridge.shared.requestBackup()
        }
        return .result()
    }
}

public struct SilentBackgroundBackupIntent: LiveActivityIntent {
    public static var title: LocalizedStringResource = "Respaldar en segundo plano"
    public static var description = IntentDescription(
        "Inicia la subida de fotos y videos en segundo plano sin abrir la aplicación (Plan Pro)."
    )
    public static var openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult {
        await BackupTriggerBridge.shared.requestSilentBackgroundBackup()
        return .result()
    }
}
