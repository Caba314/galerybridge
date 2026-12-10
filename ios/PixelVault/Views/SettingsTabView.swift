import SwiftUI
import UIKit

struct SettingsTabView: View {
    @ObservedObject var engine: SyncEngine
    let onRequestUnpair: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Respaldo automático al abrir", isOn: $engine.autoSyncEnabled)
                    Toggle("Originales sin editar (ProRAW / cámara)", isOn: $engine.preferUneditedOriginals)
                    Toggle("Incluir video de Live Photos (.mov)", isOn: $engine.includeLivePhotoVideos)
                    Toggle("Liberar espacio al terminar envío", isOn: $engine.autoPromptDeleteAfterSync)
                } header: {
                    Text("Respaldo y calidad")
                } footer: {
                    Text("Conserva calidad original sin compresión. Al activar liberar espacio, iOS te pedirá confirmar con un toque al terminar el respaldo (los archivos quedan 30 días en Eliminado recientemente).")
                }

                Section {
                    Toggle("Usar datos móviles (4G/5G)", isOn: $engine.allowCellularSync)

                    NavigationLink {
                        ConnectionSettingsView(engine: engine)
                    } label: {
                        LabeledContent("Conexión y acceso remoto") {
                            Text(routeSummaryText)
                                .foregroundStyle(engine.activeEndpoint != nil ? Color.green : Color.secondary)
                        }
                    }
                } header: {
                    Text("Red y conectividad")
                } footer: {
                    Text("En casa usa Wi-Fi local automáticamente. Fuera de casa continúa por Relay E2EE cifrado de extremo a extremo sin VPN ni apps adicionales.")
                }

                Section {
                    LabeledContent("Plan actual") {
                        Text(isProPlanActive ? "Pro · Relay 24/7" : "Gratuito · Wi-Fi local")
                            .foregroundStyle(isProPlanActive ? Color.green : Color.secondary)
                    }
                    if !isProPlanActive, let plansURL = URL(string: "https://caba314.github.io/galerybridge/#planes") {
                        Link(destination: plansURL) {
                            HStack {
                                Text("Obtener GaleryBridge Pro ($1.49/mes)")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.cyan)
                        }
                    }
                } header: {
                    Text("Plan y suscripción")
                } footer: {
                    Text(isProPlanActive
                         ? "Respaldo remoto E2EE 24/7 y experiencia libre de anuncios activos."
                         : "Wi-Fi local es gratis e ilimitado. Activa Pro en tu dispositivo receptor con tu código GB-XXXX para respaldar desde cualquier lugar.")
                }

                Section {
                    NavigationLink {
                        LinkedDevicesView(engine: engine, onRequestUnpair: onRequestUnpair)
                    } label: {
                        LabeledContent("Dispositivos vinculados") {
                            Text(pairedPixelSummary)
                                .foregroundStyle(engine.credentials != nil ? Color.primary : Color.orange)
                        }
                    }

                    NavigationLink {
                        TlsSecurityView(engine: engine)
                    } label: {
                        LabeledContent("Certificados y seguridad TLS") {
                            Text(engine.credentials != nil ? "SHA-256 fijado" : "Sin configurar")
                                .foregroundStyle(engine.credentials != nil ? Color.green : Color.secondary)
                        }
                    }

                    NavigationLink("Privacidad y licencias") {
                        LegalAndLicensesView()
                    }
                } header: {
                    Text("Dispositivos y seguridad")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Configuración")
        }
    }

    private var isProPlanActive: Bool {
        guard let creds = engine.credentials else { return false }
        let relay = creds.relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !relay.isEmpty && !(creds.e2eeKeyHex?.isEmpty ?? true)
    }

    private var pairedPixelSummary: String {
        guard let creds = engine.credentials else { return "Sin vincular" }
        return creds.pixelAlias?.isEmpty == false ? creds.pixelAlias! : "Receptor vinculado"
    }

    private var routeSummaryText: String {
        if let ep = engine.activeEndpoint {
            return friendlyRouteLabel(for: ep.routeKind)
        }
        guard let creds = engine.credentials else { return "No configurado" }
        if let relay = creds.relayBaseUrl, !relay.isEmpty {
            return "Automático (Relay E2EE)"
        }
        if !creds.remoteHost.isEmpty {
            return "Red remota configurada"
        }
        return creds.lastKnownLanHost != nil ? "Solo Wi-Fi local" : "Automático"
    }
}

// MARK: - Secondary: Local & Remote Connection

private struct ConnectionSettingsView: View {
    @ObservedObject var engine: SyncEngine
    @State private var remoteHostInput: String = ""
    @State private var remotePortInput: String = "8443"
    @State private var relayUrlInput: String = ""
    @State private var savedFeedback: Bool = false
    @State private var savedRelayFeedback: Bool = false
    @State private var showAdvancedOptions: Bool = false

    private var cleanRemoteHost: String {
        remoteHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var cleanRelayUrl: String {
        relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private var parsedRemotePort: Int {
        Int(remotePortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var saveDisabledReason: String? {
        guard let creds = engine.credentials else {
            return "Vincula primero un dispositivo receptor para guardar rutas remotas."
        }
        if !(1...65535).contains(parsedRemotePort) {
            return "El puerto red remota debe estar entre 1 y 65535."
        }
        if cleanRemoteHost == creds.remoteHost && parsedRemotePort == creds.remotePort {
            return "Sin cambios pendientes por guardar."
        }
        return nil
    }

    private var checkDisabledReason: String? {
        if engine.credentials == nil {
            return "Vincula un dispositivo receptor para probar la conexión."
        }
        if engine.isSyncing {
            return "Hay una transferencia activa en este momento."
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return "Estás en datos móviles con respaldo celular desactivado."
        }
        return nil
    }

    var body: some View {
        Form {
            Section("Estado actual") {
                LabeledContent("Interfaz de red") {
                    Text(engine.isOnLocalInterface ? "Wi-Fi local" : "Datos móviles")
                }

                LabeledContent("Ruta activa") {
                    if let ep = engine.activeEndpoint {
                        Text(friendlyRouteLabel(for: ep.routeKind))
                            .foregroundStyle(.green)
                    } else {
                        Text("Automática")
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent("Acceso remoto (4G/5G)") {
                    if let relay = engine.credentials?.relayBaseUrl, !relay.isEmpty {
                        Text("Relay E2EE activo")
                            .foregroundStyle(.green)
                    } else if let host = engine.credentials?.remoteHost, !host.isEmpty {
                        Text("Tailscale")
                            .foregroundStyle(.cyan)
                    } else {
                        Text("Solo Wi-Fi local")
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task { _ = await engine.checkPixelConnection() }
                } label: {
                    HStack {
                        if engine.isCheckingConnection {
                            ProgressView()
                                .padding(.trailing, 4)
                        }
                        Text(engine.isCheckingConnection ? "Comprobando..." : "Comprobar conexión ahora")
                    }
                }
                .disabled(engine.isCheckingConnection || checkDisabledReason != nil)

                if let reason = checkDisabledReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                LabeledContent("Descubrimiento Wi-Fi") {
                    let count = engine.discovery.discoveredPixels.count
                    if count > 0 {
                        Text("\(count) Receptor detectado")
                            .foregroundStyle(.green)
                    } else if engine.discovery.isSearching {
                        Text("Buscando...")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("En espera")
                            .foregroundStyle(.secondary)
                    }
                }

                Button("Buscar receptor en Wi-Fi") {
                    engine.discovery.restart()
                }
            } header: {
                Text("Red local (Wi-Fi)")
            } footer: {
                Text("GaleryBridge elige automáticamente la ruta más rápida: Wi-Fi local en casa, o Relay E2EE (cifrado AES-256-GCM) fuera de casa.")
            }

            Section {
                DisclosureGroup("Red remota (VPN) y servidor Relay propio", isExpanded: $showAdvancedOptions) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Servidor Relay E2EE personalizado")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("https://relay.tudominio.me", text: $relayUrlInput)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.vertical, 4)

                    Button {
                        engine.updateRelayUrl(cleanRelayUrl)
                        savedRelayFeedback = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            savedRelayFeedback = false
                        }
                    } label: {
                        HStack {
                            Text("Guardar servidor Relay")
                            Spacer()
                            if savedRelayFeedback {
                                Label("Guardado", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(engine.credentials == nil || cleanRelayUrl == (engine.credentials?.relayBaseUrl ?? ""))

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Red remota / VPN (opcional)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("IP o hostname remoto del receptor", text: $remoteHostInput)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Puerto remoto (8443)", text: $remotePortInput)
                            .keyboardType(.numberPad)
                    }
                    .padding(.vertical, 4)

                    Button {
                        engine.updateRemoteRoute(
                            remoteHost: cleanRemoteHost,
                            remotePort: parsedRemotePort > 0 ? parsedRemotePort : 8443,
                        )
                        savedFeedback = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            savedFeedback = false
                        }
                    } label: {
                        HStack {
                            Text("Guardar ruta remota")
                            Spacer()
                            if savedFeedback {
                                Label("Guardado", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(saveDisabledReason != nil)

                    if let reason = saveDisabledReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    NavigationLink("IP y puerto manual") {
                        AdvancedNetworkView(engine: engine)
                    }
                }
            } header: {
                Text("Conexión avanzada (opcional)")
            } footer: {
                Text("Solo necesario si prefieres usar tu propia red Tailscale o alojar tu propio servidor Relay.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Local y remoto")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadCredentials()
        }
        .onChange(of: engine.credentials) { _, _ in
            loadCredentials()
        }
    }

    private func loadCredentials() {
        remoteHostInput = engine.credentials?.remoteHost ?? ""
        remotePortInput = String(engine.credentials?.remotePort ?? 8443)
        relayUrlInput = engine.credentials?.relayBaseUrl ?? ""
    }
}

// MARK: - Secondary: Advanced IP & Port Configuration

private struct AdvancedNetworkView: View {
    @ObservedObject var engine: SyncEngine
    @State private var lanHostInput: String = ""
    @State private var lanPortInput: String = "8443"
    @State private var remoteHostInput: String = ""
    @State private var remotePortInput: String = "8443"
    @State private var savedConfirmation: Bool = false

    private var cleanLanHost: String {
        lanHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedLanPort: Int {
        Int(lanPortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var cleanRemoteHost: String {
        remoteHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var parsedRemotePort: Int {
        Int(remotePortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var saveDisabledReason: String? {
        guard let creds = engine.credentials else {
            return "No hay un dispositivo receptor vinculado. Para emparejar usando IP manual, entra a Dispositivos vinculados."
        }
        if !cleanLanHost.isEmpty && !(1...65535).contains(parsedLanPort) {
            return "El puerto LAN debe estar entre 1 y 65535."
        }
        if !cleanRemoteHost.isEmpty && !(1...65535).contains(parsedRemotePort) {
            return "El puerto red remota debe estar entre 1 y 65535."
        }
        let existingLanHost = creds.lastKnownLanHost ?? ""
        let existingLanPort = creds.lastKnownLanPort ?? 8443
        let sameLan = cleanLanHost == existingLanHost && (cleanLanHost.isEmpty || parsedLanPort == existingLanPort)
        let sameRemote = cleanRemoteHost == creds.remoteHost && (cleanRemoteHost.isEmpty || parsedRemotePort == creds.remotePort)
        if sameLan && sameRemote {
            return "No hay cambios respecto a la configuración guardada."
        }
        return nil
    }

    var body: some View {
        Form {
            if engine.credentials == nil {
                Section {
                    Text("Aún no hay un dispositivo receptor vinculado. Si necesitas ingresar IP y puerto manualmente durante el emparejamiento, usa la vista de vinculación.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    NavigationLink("Ir a Vincular receptor") {
                        PairingView(engine: engine)
                    }
                }
            } else {
                Section {
                    LabeledContent("Host LAN de respaldo") {
                        TextField("Opcional (ej. 192.168.1.68)", text: $lanHostInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Puerto LAN") {
                        TextField("8443", text: $lanPortInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                } header: {
                    Text("Endpoint LAN manual")
                } footer: {
                    Text("Se usa como respaldo si el descubrimiento mDNS/Bonjour está bloqueado en el router.")
                }

                Section {
                    LabeledContent("Host remoto red remota") {
                        TextField("100.x.x.x o .ts.net", text: $remoteHostInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent("Puerto remoto") {
                        TextField("8443", text: $remotePortInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                } header: {
                    Text("Endpoint Tailscale")
                }

                Section {
                    Button {
                        engine.updateNetworkRoutes(
                            lanHost: cleanLanHost,
                            lanPort: parsedLanPort > 0 ? parsedLanPort : 8443,
                            remoteHost: cleanRemoteHost,
                            remotePort: parsedRemotePort > 0 ? parsedRemotePort : 8443,
                        )
                        savedConfirmation = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            savedConfirmation = false
                        }
                    } label: {
                        HStack {
                            Text("Guardar configuración avanzada")
                            Spacer()
                            if savedConfirmation {
                                Label("Guardado", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(saveDisabledReason != nil)

                    if let reason = saveDisabledReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("IP y puerto avanzados")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadCredentials()
        }
        .onChange(of: engine.credentials) { _, _ in
            loadCredentials()
        }
    }

    private func loadCredentials() {
        lanHostInput = engine.credentials?.lastKnownLanHost ?? ""
        lanPortInput = String(engine.credentials?.lastKnownLanPort ?? 8443)
        remoteHostInput = engine.credentials?.remoteHost ?? ""
        remotePortInput = String(engine.credentials?.remotePort ?? 8443)
    }
}

// MARK: - Secondary: Linked Devices

private struct LinkedDevicesView: View {
    @ObservedObject var engine: SyncEngine
    let onRequestUnpair: () -> Void

    var body: some View {
        if let creds = engine.credentials {
            Form {
                Section("Receptor vinculado") {
                    if let alias = creds.pixelAlias, !alias.isEmpty {
                        LabeledContent("Nombre / Alias", value: alias)
                    }
                    LabeledContent("ID del receptor") {
                        Text(creds.pixelId)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let free = engine.pixelFreeBytes {
                        LabeledContent("Espacio disponible", value: formatByteCount(free))
                    }
                    if let ep = engine.activeEndpoint {
                        LabeledContent("Ruta activa", value: "\(friendlyRouteLabel(for: ep.routeKind)) · \(ep.host)")
                    }
                }

                Section("Este iPhone en el receptor") {
                    if let deviceName = creds.deviceName, !deviceName.isEmpty {
                        LabeledContent("Nombre asignado", value: deviceName)
                    }
                    if let folder = creds.deviceFolderName, !folder.isEmpty {
                        LabeledContent("Carpeta destino", value: "Pictures/GaleryBridge/\(folder)")
                    }
                    LabeledContent("ID de dispositivo") {
                        Text(creds.deviceId)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        Task { _ = await engine.checkPixelConnection() }
                    } label: {
                        HStack {
                            if engine.isCheckingConnection {
                                ProgressView().padding(.trailing, 4)
                            }
                            Text(engine.isCheckingConnection ? "Comprobando..." : "Comprobar conexión")
                        }
                    }
                    .disabled(engine.isCheckingConnection || checkDisabledReason != nil)

                    if let reason = checkDisabledReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button("Desvincular este iPhone", role: .destructive) {
                        onRequestUnpair()
                    }
                } footer: {
                    Text("Al desvincular se borran las credenciales de Keychain. Los respaldos ya guardados en el receptor se mantienen intactos.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Dispositivos vinculados")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            PairingView(engine: engine)
        }
    }

    private var checkDisabledReason: String? {
        if engine.isSyncing {
            return "Comprobación no disponible durante una transferencia activa."
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return "En datos móviles con respaldo celular desactivado."
        }
        return nil
    }
}

// MARK: - Secondary: TLS Security & Certificates

private struct TlsSecurityView: View {
    @ObservedObject var engine: SyncEngine
    @State private var copiedFingerprint: Bool = false

    var body: some View {
        Form {
            if let creds = engine.credentials {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Huella SHA-256 del certificado fijado")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(creds.tlsFingerprintHex)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)

                    Button {
                        UIPasteboard.general.string = creds.tlsFingerprintHex
                        copiedFingerprint = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedFingerprint = false
                        }
                    } label: {
                        HStack {
                            Label("Copiar huella SHA-256", systemImage: "doc.on.doc")
                            Spacer()
                            if copiedFingerprint {
                                Text("Copiado")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                } header: {
                    Text("Certificate Pinning (TLS)")
                } footer: {
                    Text("Cada conexión HTTPS por Wi-Fi o red remota verifica exactamente esta huella del certificado EC P-256 del receptor antes de transmitir fotos o tokens.")
                }

                Section("Almacenamiento e integridad") {
                    LabeledContent("Credenciales", value: "Keychain protegido")
                    LabeledContent("Verificación de archivos", value: "SHA-256 extremo a extremo")
                    LabeledContent("Token activo", value: "Bearer vinculado")
                }
            } else {
                Section {
                    Label("Sin certificado fijado todavía", systemImage: "lock.slash")
                        .foregroundStyle(.orange)
                    Text("Durante el primer emparejamiento mediante el código de 6 dígitos, GaleryBridge lee y fija la huella SHA-256 del certificado TLS del receptor dentro del Keychain del iPhone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Seguridad TLS")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Secondary: Privacy, Terms & Open Source Licenses

private struct LegalAndLicensesView: View {
    var body: some View {
        Form {
            Section("Privacidad (Zero-Knowledge)") {
                Text("GaleryBridge no recopila, analiza ni almacena tus fotos o videos. En Wi-Fi local la transferencia es directa; de forma remota cada fragmento se cifra con AES-256-GCM de extremo a extremo antes de salir de este dispositivo.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Independencia y uso") {
                Text("GaleryBridge es una herramienta independiente para transferir y respaldar archivos entre tus propios dispositivos. No está afiliada ni patrocinada por Apple Inc., Google LLC ni terceros.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Licencias Open Source") {
                LabeledContent("OkHttp", value: "Apache 2.0")
                LabeledContent("ZXing Core", value: "Apache 2.0")
                LabeledContent("gorilla/websocket", value: "BSD-2-Clause")
                LabeledContent("Caddy", value: "Apache 2.0")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Privacidad y licencias")
        .navigationBarTitleDisplayMode(.inline)
    }
}
