import Foundation

enum TransferState: String, Codable, Sendable {
    case discovered
    case queued
    case transferring
    case received
    case hashVerified = "hash_verified"
    case visibleInMediaStore = "visible_in_media_store"
    case awaitingGooglePhotos = "awaiting_google_photos"
    case cloudVerified = "cloud_verified"
    case failed

    var displayLabel: String {
        switch self {
        case .discovered: return "Descubierto"
        case .queued: return "En cola"
        case .transferring: return "Enviando"
        case .received: return "Recibido"
        case .hashVerified: return "Hash verificado"
        case .visibleInMediaStore: return "En galería Pixel"
        case .awaitingGooglePhotos: return "Respaldado en receptor"
        case .cloudVerified: return "Verificado en la nube"
        case .failed: return "Error (reintentará)"
        }
    }

    var isCompletedOnPixel: Bool {
        switch self {
        case .hashVerified, .visibleInMediaStore, .awaitingGooglePhotos, .cloudVerified:
            return true
        default:
            return false
        }
    }
}

enum InventoryResourceKind: String, Codable, Sendable {
    case primary
    case livePhotoVideo
}

struct InventoryItem: Codable, Identifiable, Equatable, Sendable {
    static let pairedVideoAssetIdSuffix = "::pairedVideo"

    var id: String { assetId }
    let assetId: String
    var filename: String
    var mimeType: String
    var isVideo: Bool
    var byteCount: Int64
    var createdAtISO: String
    var sha256: String?
    var transferId: String?
    var mediaStoreUri: String?
    var state: TransferState
    var uploadedChunks: Int
    var totalChunks: Int
    var lastError: String?
    var updatedAt: Date
    var phAssetId: String? = nil
    var resourceKind: InventoryResourceKind? = nil
    var targetFolder: String? = nil

    var photoLibraryAssetId: String {
        if let phAssetId, !phAssetId.isEmpty {
            return phAssetId
        }
        if assetId.hasSuffix(Self.pairedVideoAssetIdSuffix) {
            return String(assetId.dropLast(Self.pairedVideoAssetIdSuffix.count))
        }
        return assetId
    }

    var isLivePhotoVideo: Bool {
        resourceKind == .livePhotoVideo || assetId.hasSuffix(Self.pairedVideoAssetIdSuffix)
    }
}

struct DiscoveredPixel: Identifiable, Equatable, Sendable {
    enum RouteKind: String, Sendable {
        case lan = "LAN (Bonjour)"
        case remote = "Red remota"
        case relay = "Relay E2EE"
        case manual = "Manual"
    }

    var id: String { relayBaseUrl ?? "\(host):\(port)" }
    let name: String
    let host: String
    let port: Int
    let pixelId: String?
    let alias: String?
    let fingerprintPrefix: String?
    let routeKind: RouteKind
    let relayBaseUrl: String?

    init(
        name: String,
        host: String,
        port: Int,
        pixelId: String?,
        alias: String? = nil,
        fingerprintPrefix: String?,
        routeKind: RouteKind,
        relayBaseUrl: String? = nil,
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.pixelId = pixelId
        self.alias = alias
        self.fingerprintPrefix = fingerprintPrefix
        self.routeKind = routeKind
        self.relayBaseUrl = relayBaseUrl
    }

    var baseURL: URL? {
        if let relayBaseUrl, !relayBaseUrl.isEmpty {
            return URL(string: relayBaseUrl)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = port
        return components.url
    }
}

struct PairingCredentials: Codable, Equatable, Sendable {
    let deviceId: String
    let accessToken: String
    let pixelId: String
    let tlsFingerprintHex: String
    var remoteHost: String
    var remotePort: Int
    var lastKnownLanHost: String?
    var lastKnownLanPort: Int?
    var pixelAlias: String? = nil
    var deviceFolderName: String? = nil
    var deviceName: String? = nil
    var relayBaseUrl: String? = nil
    var e2eeKeyHex: String? = nil
    var isProLicensed: Bool? = nil

    var isProPlanActive: Bool {
        if let licensed = isProLicensed {
            return licensed
        }
        return !(e2eeKeyHex?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    var hasActiveRelayRoute: Bool {
        let relay = relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = e2eeKeyHex?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !relay.isEmpty && !key.isEmpty
    }
}

struct HealthResponse: Codable, Sendable {
    let protocolVersion: Int
    let pixelId: String
    let alias: String?
    let freeBytes: Int64
    let port: Int?
    let lanIp: String?
    let tailscaleIp: String?
    let monthlyUsedBytes: Int64?
    let monthlyLimitBytes: Int64?
    let retentionDays: Int?
    let proEmail: String?

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case pixelId
        case alias
        case freeBytes
        case port
        case lanIp
        case tailscaleIp
        case monthlyUsedBytes
        case monthlyLimitBytes
        case retentionDays
        case proEmail
    }
}

struct RetentionUpdateRequest: Codable, Sendable {
    let retentionDays: Int
}

struct RetentionUpdateResponse: Codable, Sendable {
    let retentionDays: Int
}

struct PairRequest: Codable, Sendable {
    let pairingCode: String
    let deviceName: String
}

struct PairResponse: Codable, Sendable {
    let deviceId: String
    let accessToken: String
    let pixelId: String
    let folderName: String?
    let port: Int?
    let lanIp: String?
    let tailscaleIp: String?
    let e2eeKey: String?
    let relayUrl: String?
}

struct BeginTransferRequest: Codable, Sendable {
    let assetId: String
    let filename: String
    let mimeType: String
    let byteCount: Int64
    let createdAt: String
    let sha256: String
    var preferredChunkBytes: Int? = nil
}

struct BeginTransferResponse: Codable, Sendable {
    let transferId: String
    let chunkBytes: Int
    let alreadyReceived: Bool
    let receivedChunks: [Int]?
    let targetFolder: String?
}

struct PutChunkResponse: Codable, Sendable {
    let accepted: Bool
}

struct CompleteTransferResponse: Codable, Sendable {
    let state: String
    let sha256: String
    let mediaStoreUri: String
    let targetFolder: String?
}

struct TransferStatusResponse: Codable, Sendable {
    let transferId: String
    let state: String
    let sha256: String?
    let mediaStoreUri: String?
    let targetFolder: String?
}

struct ServerErrorResponse: Codable, Sendable {
    let error: String
}
