import Foundation
import Network

@MainActor
final class PixelDiscoveryService: NSObject, ObservableObject {
    @Published private(set) var discoveredPixels: [DiscoveredPixel] = []
    @Published private(set) var isSearching: Bool = false
    @Published private(set) var discoveryError: String?

    private var nwBrowser: NWBrowser?
    private var resolvingConnections: [String: NWConnection] = [:]
    private var resolvingServices: [String: NetService] = [:]
    private var serviceMetadataByKey: [String: (pixelId: String?, alias: String?, fp: String?)] = [:]
    private let browserQueue = DispatchQueue(label: "com.pixelvault.discovery", qos: .userInitiated)

    func start() {
        if nwBrowser != nil, discoveryError == nil {
            return
        }
        restart()
    }

    func restart() {
        stop()
        discoveredPixels = []
        discoveryError = nil
        isSearching = true

        let params = NWParameters()
        params.includePeerToPeer = true
        params.prohibitedInterfaceTypes = [.cellular]

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: "_galerybridge._tcp", domain: nil),
            using: params,
        )

        browser.stateUpdateHandler = { [weak self, weak browser] newState in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.nwBrowser === browser else { return }
                self.handleBrowserState(newState)
            }
        }

        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.nwBrowser === browser else { return }
                self.handleBrowseResults(results)
            }
        }

        self.nwBrowser = browser
        print("[PixelDiscovery] Starting NWBrowser for _galerybridge._tcp")
        browser.start(queue: browserQueue)
    }

    func stop() {
        nwBrowser?.cancel()
        nwBrowser = nil

        for (_, conn) in resolvingConnections {
            conn.cancel()
        }
        resolvingConnections.removeAll()

        for (_, service) in resolvingServices {
            service.stop()
            service.delegate = nil
        }
        resolvingServices.removeAll()
        serviceMetadataByKey.removeAll()
        isSearching = false
    }

    private func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            print("[PixelDiscovery] NWBrowser ready")
            isSearching = true
            discoveryError = nil
        case .waiting(let error):
            print("[PixelDiscovery] NWBrowser waiting: \(error)")
            isSearching = false
            discoveryError = Self.describeNetworkError(error)
        case .failed(let error):
            print("[PixelDiscovery] NWBrowser failed: \(error)")
            isSearching = false
            discoveryError = "Error de red local: \(error.localizedDescription)"
        case .cancelled:
            isSearching = false
        case .setup:
            break
        @unknown default:
            break
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var activeNames = Set<String>()

        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else {
                continue
            }
            activeNames.insert(name)

            var pixelId: String?
            var alias: String?
            var fp: String?
            if case .bonjour(let txt) = result.metadata {
                pixelId = txt["pixelId"]
                let rawAlias = txt["alias"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                alias = (rawAlias?.isEmpty == false) ? rawAlias : nil
                fp = txt["fp"]
            }

            let key = "\(name)|\(type)|\(domain)"
            serviceMetadataByKey[key] = (pixelId: pixelId, alias: alias, fp: fp)
            print("[PixelDiscovery] Found service name=\(name) type=\(type) domain=\(domain) pixelId=\(pixelId ?? "nil") alias=\(alias ?? "nil")")

            let alreadyResolved = discoveredPixels.contains { $0.name == name }
            if !alreadyResolved {
                resolveViaNWConnection(result: result, key: key, name: name, pixelId: pixelId, alias: alias, fp: fp)
                resolveViaNetService(key: key, name: name, type: type, domain: domain)
            }
        }

        discoveredPixels.removeAll { !activeNames.contains($0.name) }
    }

    private func resolveViaNWConnection(
        result: NWBrowser.Result,
        key: String,
        name: String,
        pixelId: String?,
        alias: String?,
        fp: String?,
    ) {
        guard resolvingConnections[key] == nil else { return }

        let tcpParams = NWParameters.tcp
        tcpParams.prohibitedInterfaceTypes = [.cellular]
        if let ipOptions = tcpParams.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }

        let conn = NWConnection(to: result.endpoint, using: tcpParams)
        resolvingConnections[key] = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    if case .hostPort(let host, let port) = conn.currentPath?.remoteEndpoint,
                       let hostStr = Self.extractHostString(host),
                       !hostStr.hasPrefix("127."),
                       !hostStr.hasPrefix("169.254.")
                    {
                        print("[PixelDiscovery] NWConnection resolved \(name) -> \(hostStr):\(port.rawValue)")
                        let meta = self.serviceMetadataByKey[key]
                        let pixel = DiscoveredPixel(
                            name: name,
                            host: hostStr,
                            port: Int(port.rawValue),
                            pixelId: meta?.pixelId ?? pixelId,
                            alias: meta?.alias ?? alias,
                            fingerprintPrefix: meta?.fp ?? fp,
                            routeKind: .lan,
                        )
                        self.upsertResolved(pixel)
                        self.cancelProbe(forKey: key)
                    } else {
                        print("[PixelDiscovery] NWConnection ready without IPv4 remoteEndpoint for \(name): \(String(describing: conn.currentPath?.remoteEndpoint))")
                        conn.cancel()
                        self.resolvingConnections.removeValue(forKey: key)
                    }
                case .failed(let error):
                    print("[PixelDiscovery] NWConnection probe failed for \(name): \(error)")
                    conn.cancel()
                    self.resolvingConnections.removeValue(forKey: key)
                case .waiting(let error):
                    print("[PixelDiscovery] NWConnection probe waiting for \(name): \(error)")
                default:
                    break
                }
            }
        }

        conn.start(queue: browserQueue)

        Task { @MainActor [weak self, weak conn] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, let conn else { return }
            if let pending = self.resolvingConnections[key], pending === conn {
                self.resolvingConnections.removeValue(forKey: key)
                pending.cancel()
            }
        }
    }

    private func resolveViaNetService(key: String, name: String, type: String, domain: String) {
        guard resolvingServices[key] == nil else { return }

        let service = NetService(domain: domain, type: type, name: name)
        service.includesPeerToPeer = true
        service.delegate = self
        resolvingServices[key] = service
        service.resolve(withTimeout: 6.0)
    }

    private func cancelProbe(forKey key: String) {
        if let conn = resolvingConnections.removeValue(forKey: key) {
            conn.cancel()
        }
        if let service = resolvingServices.removeValue(forKey: key) {
            service.stop()
            service.delegate = nil
        }
    }

    private func upsertResolved(_ pixel: DiscoveredPixel) {
        discoveryError = nil
        if let idx = discoveredPixels.firstIndex(where: {
            $0.name == pixel.name || ($0.pixelId != nil && $0.pixelId == pixel.pixelId)
        }) {
            discoveredPixels[idx] = pixel
        } else {
            discoveredPixels.append(pixel)
        }
    }

    private nonisolated static func describeNetworkError(_ error: NWError) -> String {
        switch error {
        case .dns(let code) where code == -65570:
            return "Permiso de Red local denegado. Ve a Ajustes → Privacidad y seguridad → Red local y activa GaleryBridge."
        case .posix(let code) where code == .EPERM:
            return "Permiso de Red local bloqueado. Verifica Ajustes → Privacidad y seguridad → Red local → PixelVault."
        default:
            return "Esperando acceso a Wi-Fi local (\(error))."
        }
    }

    private nonisolated static func extractHostString(_ host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let addr):
            let raw = addr.debugDescription
            return raw.split(separator: "%", maxSplits: 1).first.map(String.init)
        case .ipv6(let addr):
            let raw = addr.debugDescription
            if raw.lowercased().hasPrefix("fe80:") {
                return nil
            }
            return raw
        case .name(let hostname, _):
            return hostname
        @unknown default:
            return nil
        }
    }
}

extension PixelDiscoveryService: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let addresses = sender.addresses ?? []
        let txtData = sender.txtRecordData()
        let port = sender.port
        let name = sender.name
        let type = sender.type
        let domain = sender.domain
        let hostName = sender.hostName

        guard port > 0 else { return }

        let txt = txtData.map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let txtPixelId = txt["pixelId"].flatMap { String(data: $0, encoding: .utf8) }
        let txtAlias = txt["alias"]
            .flatMap { String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let txtFp = txt["fp"].flatMap { String(data: $0, encoding: .utf8) }

        if let ipv4Host = Self.extractBestIPv4(from: addresses) {
            print("[PixelDiscovery] NetService resolved \(name) via sockaddr -> \(ipv4Host):\(port)")
            let key = "\(name)|\(type)|\(domain)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let meta = self.serviceMetadataByKey[key]
                let pixel = DiscoveredPixel(
                    name: name,
                    host: ipv4Host,
                    port: port,
                    pixelId: txtPixelId ?? meta?.pixelId,
                    alias: txtAlias ?? meta?.alias,
                    fingerprintPrefix: txtFp ?? meta?.fp,
                    routeKind: .lan,
                )
                self.upsertResolved(pixel)
                self.cancelProbe(forKey: key)
            }
            return
        }

        // mDNS often delivers link-local IPv6 (fe80::) before IPv4; resolve hostName (e.g. Android.local) explicitly for AF_INET.
        guard let hostName, !hostName.isEmpty else {
            print("[PixelDiscovery] NetService \(name) delivered non-IPv4 addresses without hostName yet")
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let resolvedIPv4 = Self.resolveIPv4ViaGetAddrInfo(hostName: hostName) else {
                print("[PixelDiscovery] getaddrinfo IPv4 pending/failed for \(hostName)")
                return
            }
            print("[PixelDiscovery] Resolved \(name) via getaddrinfo(\(hostName)) -> \(resolvedIPv4):\(port)")
            let key = "\(name)|\(type)|\(domain)"
            Task { @MainActor [weak self] in
                guard let self else { return }
                let meta = self.serviceMetadataByKey[key]
                let pixel = DiscoveredPixel(
                    name: name,
                    host: resolvedIPv4,
                    port: port,
                    pixelId: txtPixelId ?? meta?.pixelId,
                    alias: txtAlias ?? meta?.alias,
                    fingerprintPrefix: txtFp ?? meta?.fp,
                    routeKind: .lan,
                )
                self.upsertResolved(pixel)
                self.cancelProbe(forKey: key)
            }
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let key = "\(sender.name)|\(sender.type)|\(sender.domain)"
        print("[PixelDiscovery] NetService didNotResolve \(sender.name): \(errorDict)")
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let service = self.resolvingServices.removeValue(forKey: key) {
                service.stop()
                service.delegate = nil
            }
        }
    }

    private nonisolated static func resolveIPv4ViaGetAddrInfo(hostName: String) -> String? {
        let trimmed = hostName.hasSuffix(".") ? String(hostName.dropLast()) : hostName
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil,
        )
        var resultList: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(trimmed, nil, &hints, &resultList) == 0, let first = resultList else {
            return nil
        }
        defer { freeaddrinfo(first) }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let addr = current.pointee.ai_addr, current.pointee.ai_family == AF_INET {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    addr,
                    socklen_t(current.pointee.ai_addrlen),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST,
                ) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") {
                        return ip
                    }
                }
            }
            cursor = current.pointee.ai_next
        }
        return nil
    }

    private nonisolated static func extractBestIPv4(from addresses: [Data]) -> String? {
        for data in addresses {
            let host = data.withUnsafeBytes { rawBuffer -> String? in
                guard let baseAddress = rawBuffer.baseAddress else { return nil }
                let sockaddrPtr = baseAddress.assumingMemoryBound(to: sockaddr.self)
                guard sockaddrPtr.pointee.sa_family == UInt8(AF_INET) else { return nil }
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    sockaddrPtr,
                    socklen_t(data.count),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST,
                )
                guard result == 0 else { return nil }
                return String(cString: hostname)
            }
            if let host, !host.hasPrefix("127."), !host.hasPrefix("169.254.") {
                return host
            }
        }
        return nil
    }
}
