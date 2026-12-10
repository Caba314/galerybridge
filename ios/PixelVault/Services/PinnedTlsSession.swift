import CryptoKit
import Foundation
import Security

final class PinnedTlsSession: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var expectedFingerprintHex: String?
    private var lastObservedFingerprintHex: String?
    private var relayHost: String?
    private let trustOnFirstPairing: Bool
    private let allowsCellularAccess: Bool

    private(set) lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = allowsCellularAccess
        config.allowsExpensiveNetworkAccess = allowsCellularAccess
        config.allowsConstrainedNetworkAccess = allowsCellularAccess
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 1800
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(
        expectedFingerprintHex: String?,
        trustOnFirstPairing: Bool = false,
        allowsCellularAccess: Bool = true,
        relayHost: String? = nil,
    ) {
        self.expectedFingerprintHex = expectedFingerprintHex?.lowercased()
        self.trustOnFirstPairing = trustOnFirstPairing
        self.allowsCellularAccess = allowsCellularAccess
        let resolvedRelayHost = relayHost ?? (trustOnFirstPairing ? nil : KeychainStore.load()?.relayBaseUrl.flatMap { URL(string: $0)?.host })
        self.relayHost = resolvedRelayHost?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        super.init()
    }

    var observedFingerprintHex: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastObservedFingerprintHex
    }

    func updateExpectedFingerprint(_ hex: String?) {
        lock.lock()
        expectedFingerprintHex = hex?.lowercased()
        lock.unlock()
    }

    func updateRelayHost(_ host: String?) {
        lock.lock()
        relayHost = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.unlock()
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        lock.lock()
        let expected = expectedFingerprintHex
        let configuredRelayHost = relayHost
        lock.unlock()

        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let configuredRelayHost,
           !configuredRelayHost.isEmpty,
           challenge.protectionSpace.host.lowercased() == configuredRelayHost {
            // Relay uses standard public CA (Let's Encrypt) HTTPS; chunk payloads are E2EE AES-256-GCM.
            completionHandler(.performDefaultHandling, nil)
            return
        }

        if let observed = Self.evaluateServerTrust(
            challenge: challenge,
            expectedFingerprintHex: expected,
            trustOnFirstPairing: trustOnFirstPairing,
            completionHandler: completionHandler,
        ) {
            lock.lock()
            lastObservedFingerprintHex = observed
            lock.unlock()
        }
    }

    /// Evaluates a `URLSession` server-trust challenge against an optional pinned leaf SHA-256 hex digest.
    /// Returns the observed lowercase leaf certificate SHA-256 hex string when available.
    @discardableResult
    static func evaluateServerTrust(
        challenge: URLAuthenticationChallenge,
        expectedFingerprintHex: String?,
        trustOnFirstPairing: Bool = false,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) -> String? {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return nil
        }

        let certData = SecCertificateCopyData(leaf) as Data
        let digest = SHA256.hash(data: certData)
        let hex = digest.map { String(format: "%02x", $0) }.joined()

        if let expected = expectedFingerprintHex?.lowercased(), !expected.isEmpty {
            if constantTimeEquals(hex, expected) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return hex
        }

        if trustOnFirstPairing {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
        return hex
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in aBytes.indices {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}

/// End-to-End Encryption (AES-256-GCM) helper matching Android `E2eeCrypto.kt`.
/// Wire format: [12-byte random nonce][ciphertext][16-byte GCM tag], AAD = UTF-8("\(transferId)|\(chunkIndex)").
enum E2eeCrypto {
    enum CryptoError: LocalizedError {
        case invalidKey
        case sealingFailed

        var errorDescription: String? {
            switch self {
            case .invalidKey: return "Llave E2EE inválida (vuelve a emparejar el Pixel)."
            case .sealingFailed: return "No se pudo cifrar el fragmento E2EE."
            }
        }
    }

    static func hexToKeyData(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean.count == 64 else { return nil }
        var bytes = Data(capacity: 32)
        var idx = clean.startIndex
        for _ in 0..<32 {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        return bytes
    }

    static func encryptChunk(
        keyHex: String,
        transferId: String,
        chunkIndex: Int,
        plaintext: Data,
    ) throws -> Data {
        guard let keyData = hexToKeyData(keyHex) else {
            throw CryptoError.invalidKey
        }
        let key = SymmetricKey(data: keyData)
        let nonce = AES.GCM.Nonce()
        let aad = Data("\(transferId)|\(chunkIndex)".utf8)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        guard let combined = sealed.combined else {
            throw CryptoError.sealingFailed
        }
        return combined
    }
}
