import SwiftUI
import UIKit

struct SettingsTabView: View {
    @ObservedObject var engine: SyncEngine
    let onRequestUnpair: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle(L10n.t("Respaldo automático al abrir", "Auto-backup on launch"), isOn: $engine.autoSyncEnabled)
                    Toggle(L10n.t("Originales sin editar (ProRAW / cámara)", "Unedited originals (ProRAW / camera)"), isOn: $engine.preferUneditedOriginals)
                    Toggle(L10n.t("Incluir video de Live Photos (.mov)", "Include Live Photos video (.mov)"), isOn: $engine.includeLivePhotoVideos)
                    Toggle(L10n.t("Omitir capturas de pantalla", "Skip screenshots"), isOn: $engine.skipScreenshots)
                    Toggle(L10n.t("Liberar espacio al terminar envío", "Free up space after upload"), isOn: $engine.autoPromptDeleteAfterSync)
                    if engine.credentials != nil {
                        let retentionOptions = Array(Set([1, 2, 7, 15, 30, 60, 90, engine.receiverRetentionDays])).sorted()
                        HStack {
                            Picker(
                                L10n.t("Guardar copias en el receptor", "Keep copies on receiver"),
                                selection: Binding(
                                    get: { engine.receiverRetentionDays },
                                    set: { newDays in
                                        Task {
                                            _ = await engine.updateReceiverRetentionDays(newDays)
                                        }
                                    },
                                ),
                            ) {
                                ForEach(retentionOptions, id: \.self) { days in
                                    Text(
                                        days == 1
                                            ? L10n.t("1 día", "1 day")
                                            : L10n.t("\(days) días", "\(days) days"),
                                    )
                                    .tag(days)
                                }
                            }
                            .disabled(engine.isUpdatingRetention)
                            if engine.isUpdatingRetention {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                } header: {
                    Text(L10n.t("Respaldo y calidad", "Backup & Quality"))
                } footer: {
                    Text(
                        L10n.t(
                            "Conserva calidad original sin compresión. Puedes elegir desde aquí cuántos días se guardan las copias en tu receptor antes de limpiarse automáticamente.",
                            "Preserves original uncompressed quality. You can choose right here how many days copies stay on your receiver before auto-cleanup.",
                        ),
                    )
                }

                Section {
                    Toggle(L10n.t("Usar datos móviles (4G/5G)", "Use cellular data (4G/5G)"), isOn: $engine.allowCellularSync)

                    NavigationLink {
                        ConnectionSettingsView(engine: engine)
                    } label: {
                        LabeledContent(L10n.t("Conexión y acceso remoto", "Connection & remote access")) {
                            Text(routeSummaryText)
                                .foregroundStyle(engine.activeEndpoint != nil ? Color.green : Color.secondary)
                        }
                    }
                } header: {
                    Text(L10n.t("Red y conectividad", "Network & Connectivity"))
                } footer: {
                    Text(
                        L10n.t(
                            "En casa usa Wi-Fi local automáticamente. Fuera de casa continúa por Relay E2EE cifrado de extremo a extremo sin VPN ni apps adicionales.",
                            "Uses local Wi-Fi automatically at home. Away from home, continues over end-to-end encrypted E2EE Relay with no VPN or extra apps.",
                        ),
                    )
                }

                Section {
                    LabeledContent(L10n.t("Plan actual", "Current plan")) {
                        Text(
                            isProPlanActive
                                ? L10n.t("Pro · Relay 24/7", "Pro · 24/7 Relay")
                                : L10n.t("Gratuito · Wi-Fi local", "Free · Local Wi-Fi"),
                        )
                        .foregroundStyle(isProPlanActive ? Color.green : Color.secondary)
                    }
                    if !isProPlanActive, let plansURL = URL(string: "https://caba314.github.io/galerybridge/#planes") {
                        Link(destination: plansURL) {
                            HStack {
                                Text(L10n.t("Obtener GaleryBridge Pro ($1.49/mes)", "Get GaleryBridge Pro ($1.49/mo)"))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.cyan)
                        }
                    }
                    if isProPlanActive, !engine.proAccountEmail.isEmpty {
                        LabeledContent(L10n.t("Correo de suscripción", "Subscription email"), value: engine.proAccountEmail)
                    }
                    if isProPlanActive, let portalURL = billingPortalURL {
                        Link(destination: portalURL) {
                            HStack {
                                Text(L10n.t("Gestionar suscripción / Facturas", "Manage subscription / Billing"))
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.cyan)
                        }
                    }
                } header: {
                    Text(L10n.t("Plan y suscripción", "Plan & Subscription"))
                } footer: {
                    Text(
                        isProPlanActive
                            ? L10n.t(
                                "Respaldo remoto E2EE 24/7 y experiencia libre de anuncios activos. Límite mensual: 45 GB/mes (expansible con Tailscale).",
                                "24/7 E2EE remote backup and ad-free experience active. Monthly cap: 45 GB/mo (expandable via Tailscale).",
                            )
                            : L10n.t(
                                "Plan Gratis: 1 receptor + máx. 2 emisores, máx. 45 GB/mes (expansible con Tailscale). Activa Pro en tu receptor para respaldo 24/7.",
                                "Free Plan: 1 receiver + max 2 senders, max 45 GB/mo (expandable via Tailscale). Activate Pro on your receiver for 24/7 backup.",
                            ),
                    )
                }

                Section {
                    NavigationLink {
                        LinkedDevicesView(engine: engine, onRequestUnpair: onRequestUnpair)
                    } label: {
                        LabeledContent(L10n.t("Dispositivos vinculados", "Linked devices")) {
                            Text(pairedPixelSummary)
                                .foregroundStyle(engine.credentials != nil ? Color.primary : Color.orange)
                        }
                    }

                    NavigationLink {
                        TlsSecurityView(engine: engine)
                    } label: {
                        LabeledContent(L10n.t("Seguridad y cifrado", "Security & encryption")) {
                            Text(
                                engine.credentials != nil
                                    ? L10n.t("Protegido", "Protected")
                                    : L10n.t("Sin configurar", "Not configured"),
                            )
                            .foregroundStyle(engine.credentials != nil ? Color.green : Color.secondary)
                        }
                    }

                    NavigationLink(L10n.t("Privacidad y licencias", "Privacy & Licenses")) {
                        LegalAndLicensesView()
                    }
                } header: {
                    Text(L10n.t("Dispositivos y seguridad", "Devices & Security"))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(L10n.t("Configuración", "Settings"))
        }
    }

    private var isProPlanActive: Bool {
        engine.credentials?.isProPlanActive ?? false
    }

    private var billingPortalURL: URL? {
        var comps = URLComponents(string: "https://159-54-142-160.sslip.io/billing/portal")
        let email = engine.proAccountEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !email.isEmpty {
            comps?.queryItems = [URLQueryItem(name: "email", value: email)]
        }
        return comps?.url
    }

    private var pairedPixelSummary: String {
        guard let creds = engine.credentials else { return L10n.t("Sin vincular", "Not paired") }
        return creds.pixelAlias?.isEmpty == false ? creds.pixelAlias! : L10n.t("Receptor vinculado", "Paired receiver")
    }

    private var routeSummaryText: String {
        if let ep = engine.activeEndpoint {
            return friendlyRouteLabel(for: ep.routeKind)
        }
        guard let creds = engine.credentials else { return L10n.t("No configurado", "Not configured") }
        if creds.hasActiveRelayRoute {
            return L10n.t("Automático (Relay E2EE)", "Automatic (E2EE Relay)")
        }
        if !creds.remoteHost.isEmpty {
            return L10n.t("Red remota configurada", "Remote network configured")
        }
        return creds.lastKnownLanHost != nil
            ? L10n.t("Solo Wi-Fi local", "Local Wi-Fi only")
            : L10n.t("Automático", "Automatic")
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
    @State private var showRemoveRelayConfirm: Bool = false

    private var cleanRemoteHost: String {
        remoteHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var cleanRelayUrl: String {
        relayUrlInput.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private var relayUrlValidationError: String? {
        guard !cleanRelayUrl.isEmpty else { return nil }
        guard cleanRelayUrl.lowercased().hasPrefix("https://"),
              let url = URL(string: cleanRelayUrl),
              let host = url.host,
              !host.isEmpty else {
            return L10n.t(
                "La URL del Relay debe comenzar con https:// y tener un dominio válido.",
                "Relay URL must start with https:// and include a valid host.",
            )
        }
        return nil
    }

    private var parsedRemotePort: Int {
        Int(remotePortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private var saveDisabledReason: String? {
        guard let creds = engine.credentials else {
            return L10n.t(
                "Vincula primero un dispositivo receptor para guardar rutas remotas.",
                "Pair a receiver device first to save remote routes.",
            )
        }
        if !(1...65535).contains(parsedRemotePort) {
            return L10n.t(
                "El puerto remoto debe estar entre 1 y 65535.",
                "Remote network port must be between 1 and 65535.",
            )
        }
        if cleanRemoteHost == creds.remoteHost && parsedRemotePort == creds.remotePort {
            return L10n.t("Sin cambios pendientes por guardar.", "No pending changes to save.")
        }
        return nil
    }

    private var checkDisabledReason: String? {
        if engine.credentials == nil {
            return L10n.t(
                "Vincula un dispositivo receptor para probar la conexión.",
                "Pair a receiver device to test the connection.",
            )
        }
        if engine.isSyncing {
            return L10n.t("Hay una transferencia activa en este momento.", "A transfer is currently in progress.")
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return L10n.t(
                "Estás en datos móviles con respaldo celular desactivado.",
                "You're on cellular data with cellular backup disabled.",
            )
        }
        return nil
    }

    var body: some View {
        Form {
            Section(L10n.t("Estado actual", "Current status")) {
                LabeledContent(L10n.t("Interfaz de red", "Network interface")) {
                    Text(engine.isOnLocalInterface ? L10n.t("Wi-Fi local", "Local Wi-Fi") : L10n.t("Datos móviles", "Cellular data"))
                }

                LabeledContent(L10n.t("Ruta activa", "Active route")) {
                    if let ep = engine.activeEndpoint {
                        Text(friendlyRouteLabel(for: ep.routeKind))
                            .foregroundStyle(.green)
                    } else {
                        Text(L10n.t("Automática", "Automatic"))
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent(L10n.t("Acceso remoto (4G/5G)", "Remote access (4G/5G)")) {
                    let hasRelay = engine.credentials?.hasActiveRelayRoute ?? false
                    let hasTailscale = !(engine.credentials?.remoteHost.isEmpty ?? true)
                    if hasTailscale && hasRelay {
                        Text(L10n.t("Tailscale + Relay E2EE", "Tailscale + E2EE Relay"))
                            .foregroundStyle(.cyan)
                    } else if hasTailscale {
                        Text("Tailscale")
                            .foregroundStyle(.cyan)
                    } else if hasRelay {
                        Text(L10n.t("Relay E2EE activo", "E2EE Relay active"))
                            .foregroundStyle(.green)
                    } else {
                        Text(L10n.t("Solo Wi-Fi local", "Local Wi-Fi only"))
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
                        Text(
                            engine.isCheckingConnection
                                ? L10n.t("Comprobando...", "Checking...")
                                : L10n.t("Comprobar conexión ahora", "Check connection now"),
                        )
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
                LabeledContent(L10n.t("Descubrimiento Wi-Fi", "Wi-Fi discovery")) {
                    let count = engine.discovery.discoveredPixels.count
                    if count > 0 {
                        Text(L10n.t("\(count) Receptor detectado", "\(count) receiver detected"))
                            .foregroundStyle(.green)
                    } else if engine.discovery.isSearching {
                        Text(L10n.t("Buscando...", "Searching..."))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.t("En espera", "Idle"))
                            .foregroundStyle(.secondary)
                    }
                }

                Button(L10n.t("Buscar receptor en Wi-Fi", "Search for receiver on Wi-Fi")) {
                    engine.discovery.restart()
                }
            } header: {
                Text(L10n.t("Red local (Wi-Fi)", "Local network (Wi-Fi)"))
            } footer: {
                Text(
                    L10n.t(
                        "GaleryBridge elige automáticamente la ruta más rápida: Wi-Fi local en casa, o Relay E2EE (cifrado AES-256-GCM) fuera de casa.",
                        "GaleryBridge automatically picks the fastest route: local Wi-Fi at home, or E2EE Relay (AES-256-GCM encrypted) away from home.",
                    ),
                )
            }

            Section {
                DisclosureGroup(
                    L10n.t("Red remota (VPN) y servidor Relay propio", "Remote network (VPN) & custom Relay server"),
                    isExpanded: $showAdvancedOptions,
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("Servidor Relay E2EE personalizado", "Custom E2EE Relay server"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("https://relay.yourdomain.me", text: $relayUrlInput)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if let relayError = relayUrlValidationError {
                            Text(relayError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 4)

                    Button {
                        guard relayUrlValidationError == nil else { return }
                        engine.updateRelayUrl(cleanRelayUrl)
                        savedRelayFeedback = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            savedRelayFeedback = false
                        }
                    } label: {
                        HStack {
                            Text(L10n.t("Guardar servidor Relay", "Save Relay server"))
                            Spacer()
                            if savedRelayFeedback {
                                Label(L10n.t("Guardado", "Saved"), systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .disabled(engine.credentials == nil || relayUrlValidationError != nil || cleanRelayUrl == (engine.credentials?.relayBaseUrl ?? ""))

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("Red remota / VPN (opcional)", "Remote network / VPN (optional)"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField(L10n.t("IP o hostname remoto del receptor", "Receiver remote IP or hostname"), text: $remoteHostInput)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField(L10n.t("Puerto remoto (8443)", "Remote port (8443)"), text: $remotePortInput)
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
                            Text(L10n.t("Guardar ruta remota", "Save remote route"))
                            Spacer()
                            if savedFeedback {
                                Label(L10n.t("Guardado", "Saved"), systemImage: "checkmark.circle.fill")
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

                    if let relay = engine.credentials?.relayBaseUrl, !relay.isEmpty {
                        Button(role: .destructive) {
                            showRemoveRelayConfirm = true
                        } label: {
                            Text(L10n.t("Quitar Relay (usar solo Tailscale / Wi-Fi)", "Remove Relay (use Tailscale / Wi-Fi only)"))
                        }
                        .confirmationDialog(
                            L10n.t("¿Quitar el Relay E2EE?", "Remove E2EE Relay?"),
                            isPresented: $showRemoveRelayConfirm,
                            titleVisibility: .visible,
                        ) {
                            Button(L10n.t("Quitar Relay", "Remove Relay"), role: .destructive) {
                                relayUrlInput = ""
                                engine.updateRelayUrl("")
                                savedRelayFeedback = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                                    savedRelayFeedback = false
                                }
                            }
                            Button(L10n.t("Cancelar", "Cancel"), role: .cancel) {}
                        } message: {
                            Text(L10n.t(
                                "El respaldo remoto solo funcionará si tienes Tailscale configurado o estás en tu Wi-Fi local.",
                                "Remote backup will only work if Tailscale is configured or when you're on your local Wi-Fi.",
                            ))
                        }
                    }

                    NavigationLink(L10n.t("IP y puerto manual", "Manual IP & port")) {
                        AdvancedNetworkView(engine: engine)
                    }
                }
            } header: {
                Text(L10n.t("Conexión remota: Relay E2EE o Tailscale", "Remote access: E2EE Relay or Tailscale"))
            } footer: {
                Text(
                    L10n.t(
                        "Orden automático: Wi-Fi local → Tailscale (si está configurado) → Relay E2EE.\n\n• Relay E2EE 24/7 (Recomendado): funciona automáticamente al activar Pro en tu receptor, sin instalar VPN.\n• Cambiar a solo Tailscale: instala Tailscale en ambos teléfonos, escribe arriba la IP 100.x.y.z de tu receptor y puerto 8443, toca «Guardar ruta remota» y luego toca «Quitar Relay» (o borra la URL del Relay) para no pasar por el servidor Relay.",
                        "Automatic priority: Local Wi-Fi → Tailscale (if configured) → E2EE Relay.\n\n• 24/7 E2EE Relay (Recommended): works automatically once Pro is active on your receiver—no VPN needed.\n• Switch to Tailscale only: install Tailscale on both phones, enter your receiver's 100.x.y.z IP and port 8443 above, tap \"Save remote route\", then tap \"Remove Relay\" (or clear the Relay URL) so traffic never goes through the Relay server.",
                    ),
                )
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(L10n.t("Local y remoto", "Local & Remote"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadCredentials()
        }
        .onChange(of: engine.credentials) { oldValue, newValue in
            let prevRemoteHost = oldValue?.remoteHost ?? ""
            let prevRemotePort = String(oldValue?.remotePort ?? 8443)
            let prevRelayUrl = oldValue?.relayBaseUrl ?? ""
            if remoteHostInput == prevRemoteHost {
                remoteHostInput = newValue?.remoteHost ?? ""
            }
            if remotePortInput == prevRemotePort {
                remotePortInput = String(newValue?.remotePort ?? 8443)
            }
            if relayUrlInput == prevRelayUrl {
                relayUrlInput = newValue?.relayBaseUrl ?? ""
            }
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
            return L10n.t(
                "No hay un dispositivo receptor vinculado. Para emparejar usando IP manual, entra a Dispositivos vinculados.",
                "No receiver device is paired. To pair using a manual IP, open Linked devices.",
            )
        }
        if !cleanLanHost.isEmpty && !(1...65535).contains(parsedLanPort) {
            return L10n.t(
                "El puerto LAN debe estar entre 1 y 65535.",
                "LAN port must be between 1 and 65535.",
            )
        }
        if !cleanRemoteHost.isEmpty && !(1...65535).contains(parsedRemotePort) {
            return L10n.t(
                "El puerto remoto debe estar entre 1 y 65535.",
                "Remote network port must be between 1 and 65535.",
            )
        }
        let existingLanHost = creds.lastKnownLanHost ?? ""
        let existingLanPort = creds.lastKnownLanPort ?? 8443
        let sameLan = cleanLanHost == existingLanHost && (cleanLanHost.isEmpty || parsedLanPort == existingLanPort)
        let sameRemote = cleanRemoteHost == creds.remoteHost && (cleanRemoteHost.isEmpty || parsedRemotePort == creds.remotePort)
        if sameLan && sameRemote {
            return L10n.t(
                "No hay cambios respecto a la configuración guardada.",
                "No changes compared to the saved configuration.",
            )
        }
        return nil
    }

    var body: some View {
        Form {
            if engine.credentials == nil {
                Section {
                    Text(
                        L10n.t(
                            "Aún no hay un dispositivo receptor vinculado. Si necesitas ingresar IP y puerto manualmente durante el emparejamiento, usa la vista de vinculación.",
                            "No receiver device is paired yet. If you need to enter an IP and port manually while pairing, use the pairing screen.",
                        ),
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    NavigationLink(L10n.t("Ir a Vincular receptor", "Go to Pair Receiver")) {
                        PairingView(engine: engine)
                    }
                }
            } else {
                Section {
                    LabeledContent(L10n.t("Host LAN de respaldo", "Fallback LAN host")) {
                        TextField(L10n.t("Opcional (ej. 192.168.1.68)", "Optional (e.g. 192.168.1.68)"), text: $lanHostInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent(L10n.t("Puerto LAN", "LAN port")) {
                        TextField("8443", text: $lanPortInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                } header: {
                    Text(L10n.t("Endpoint LAN manual", "Manual LAN endpoint"))
                } footer: {
                    Text(
                        L10n.t(
                            "Se usa como respaldo si el descubrimiento mDNS/Bonjour está bloqueado en el router.",
                            "Used as a fallback if mDNS/Bonjour discovery is blocked by your router.",
                        ),
                    )
                }

                Section {
                    LabeledContent(L10n.t("Host remoto (Tailscale)", "Remote network host")) {
                        TextField(L10n.t("100.x.x.x o .ts.net", "100.x.x.x or .ts.net"), text: $remoteHostInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    LabeledContent(L10n.t("Puerto remoto", "Remote port")) {
                        TextField("8443", text: $remotePortInput)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                } header: {
                    Text(L10n.t("Endpoint Tailscale", "Tailscale endpoint"))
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
                            Text(L10n.t("Guardar configuración avanzada", "Save advanced settings"))
                            Spacer()
                            if savedConfirmation {
                                Label(L10n.t("Guardado", "Saved"), systemImage: "checkmark.circle.fill")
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
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(L10n.t("IP y puerto avanzados", "Advanced IP & Port"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadCredentials()
        }
        .onChange(of: engine.credentials) { oldValue, newValue in
            let prevLanHost = oldValue?.lastKnownLanHost ?? ""
            let prevLanPort = String(oldValue?.lastKnownLanPort ?? 8443)
            let prevRemoteHost = oldValue?.remoteHost ?? ""
            let prevRemotePort = String(oldValue?.remotePort ?? 8443)
            if lanHostInput == prevLanHost {
                lanHostInput = newValue?.lastKnownLanHost ?? ""
            }
            if lanPortInput == prevLanPort {
                lanPortInput = String(newValue?.lastKnownLanPort ?? 8443)
            }
            if remoteHostInput == prevRemoteHost {
                remoteHostInput = newValue?.remoteHost ?? ""
            }
            if remotePortInput == prevRemotePort {
                remotePortInput = String(newValue?.remotePort ?? 8443)
            }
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
                Section(L10n.t("Receptor vinculado", "Paired receiver")) {
                    if let alias = creds.pixelAlias, !alias.isEmpty {
                        LabeledContent(L10n.t("Nombre / Alias", "Name / Alias"), value: alias)
                    }
                    LabeledContent(L10n.t("ID del receptor", "Receiver ID")) {
                        Text(creds.pixelId)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let free = engine.pixelFreeBytes {
                        LabeledContent(L10n.t("Espacio disponible", "Available space"), value: formatByteCount(free))
                    }
                    if let ep = engine.activeEndpoint {
                        LabeledContent(L10n.t("Ruta activa", "Active route"), value: "\(friendlyRouteLabel(for: ep.routeKind)) · \(ep.host)")
                    }
                }

                let deviceNounEs = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
                Section(L10n.t("Este \(deviceNounEs) en el receptor", "This \(deviceNounEs) on the receiver")) {
                    if let deviceName = creds.deviceName, !deviceName.isEmpty {
                        LabeledContent(L10n.t("Nombre asignado", "Assigned name"), value: deviceName)
                    }
                    if let folder = creds.deviceFolderName, !folder.isEmpty {
                        LabeledContent(L10n.t("Carpeta destino", "Destination folder"), value: "Pictures/GaleryBridge/\(folder)")
                    }
                    LabeledContent(L10n.t("ID de dispositivo", "Device ID")) {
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
                            Text(
                                engine.isCheckingConnection
                                    ? L10n.t("Comprobando...", "Checking...")
                                    : L10n.t("Comprobar conexión", "Check connection"),
                            )
                        }
                    }
                    .disabled(engine.isCheckingConnection || checkDisabledReason != nil)

                    if let reason = checkDisabledReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Button(L10n.t("Desvincular este \(deviceNounEs)", "Unpair this \(deviceNounEs)"), role: .destructive) {
                        onRequestUnpair()
                    }
                } footer: {
                    Text(
                        L10n.t(
                            "Al desvincular se borra la conexión guardada en este dispositivo. Los respaldos ya guardados en el receptor se mantienen intactos.",
                            "Unpairing removes the saved connection on this device. Backups already saved on your receiver remain intact.",
                        ),
                    )
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle(L10n.t("Dispositivos vinculados", "Linked Devices"))
            .navigationBarTitleDisplayMode(.inline)
        } else {
            PairingView(engine: engine)
        }
    }

    private var checkDisabledReason: String? {
        if engine.isSyncing {
            return L10n.t(
                "Comprobación no disponible durante una transferencia activa.",
                "Connection check unavailable during an active transfer.",
            )
        }
        if !engine.allowCellularSync && !engine.isOnLocalInterface {
            return L10n.t(
                "En datos móviles con respaldo celular desactivado.",
                "On cellular data with cellular backup disabled.",
            )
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
                        Text(L10n.t("Huella SHA-256 del certificado fijado", "Pinned certificate SHA-256 fingerprint"))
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
                            Label(L10n.t("Copiar huella SHA-256", "Copy SHA-256 fingerprint"), systemImage: "doc.on.doc")
                            Spacer()
                            if copiedFingerprint {
                                Text(L10n.t("Copiado", "Copied"))
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                } header: {
                    Text("Certificate Pinning (TLS)")
                } footer: {
                    Text(
                        L10n.t(
                            "Cada conexión HTTPS por Wi-Fi o red remota verifica exactamente esta huella del certificado EC P-256 del receptor antes de transmitir fotos o tokens.",
                            "Every HTTPS connection over Wi-Fi or remote network verifies this exact EC P-256 certificate fingerprint on the receiver before transmitting photos or tokens.",
                        ),
                    )
                }

                Section(L10n.t("Almacenamiento e integridad", "Storage & integrity")) {
                    LabeledContent(L10n.t("Credenciales", "Credentials"), value: L10n.t("Keychain protegido", "Protected Keychain"))
                    LabeledContent(L10n.t("Verificación de archivos", "File verification"), value: L10n.t("SHA-256 extremo a extremo", "End-to-end SHA-256"))
                    LabeledContent(L10n.t("Token activo", "Active token"), value: L10n.t("Bearer vinculado", "Paired Bearer"))
                }
            } else {
                Section {
                    Label(L10n.t("Sin certificado fijado todavía", "No certificate pinned yet"), systemImage: "lock.slash")
                        .foregroundStyle(.orange)
                    Text(
                        L10n.t(
                            "Durante el primer emparejamiento mediante el código de 6 dígitos, GaleryBridge lee y fija la huella SHA-256 del certificado TLS del receptor dentro del Keychain del iPhone.",
                            "During initial pairing using the 6-digit code, GaleryBridge reads and pins the receiver's TLS certificate SHA-256 fingerprint in your iPhone's Keychain.",
                        ),
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(L10n.t("Seguridad TLS", "TLS Security"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Secondary: Privacy, Terms & Open Source Licenses

private struct LegalAndLicensesView: View {
    var body: some View {
        Form {
            Section(L10n.t("Privacidad (Zero-Knowledge)", "Privacy (Zero-Knowledge)")) {
                Text(
                    L10n.t(
                        "GaleryBridge no recopila, analiza ni almacena tus fotos o videos. En Wi-Fi local la transferencia es directa; de forma remota cada fragmento se cifra con AES-256-GCM de extremo a extremo antes de salir de este dispositivo.",
                        "GaleryBridge does not collect, analyze, or store your photos or videos. Over local Wi-Fi transfers are direct; remotely, every chunk is end-to-end encrypted with AES-256-GCM before leaving this device.",
                    ),
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            Section(L10n.t("Independencia y uso", "Independence & usage")) {
                Text(
                    L10n.t(
                        "GaleryBridge es una herramienta independiente para transferir y respaldar archivos entre tus propios dispositivos. No está afiliada ni patrocinada por Apple Inc., Google LLC ni terceros.",
                        "GaleryBridge is an independent tool for transferring and backing up files between your own devices. It is not affiliated with or sponsored by Apple Inc., Google LLC, or any third party.",
                    ),
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            Section(L10n.t("Licencias Open Source", "Open Source Licenses")) {
                LabeledContent("OkHttp", value: "Apache 2.0")
                LabeledContent("ZXing Core", value: "Apache 2.0")
                LabeledContent("gorilla/websocket", value: "BSD-2-Clause")
                LabeledContent("Caddy", value: "Apache 2.0")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle(L10n.t("Privacidad y licencias", "Privacy & Licenses"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
