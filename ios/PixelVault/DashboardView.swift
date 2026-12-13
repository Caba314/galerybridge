import Photos
import Security
import SwiftUI

struct AppUpdateInfo: Sendable, Identifiable {
    let id: String
    let currentVersion: String
    let latestVersion: String
    let downloadURL: URL
    let releaseNotes: String
}

enum AppUpdateChecker {
    // Set to false once GaleryBridge is distributed via the Apple App Store.
    static let isEnabled: Bool = true

    private static let releasesAPIURL = URL(string: "https://api.github.com/repos/Caba314/galerybridge/releases/latest")!
    private static let lastCheckKey = "galerybridge_update_last_check_ts"
    private static let dismissedVersionKey = "galerybridge_update_dismissed_version"
    private static let cooldownSeconds: TimeInterval = 6 * 60 * 60 // 6 hours

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
        let tag_name: String
        let html_url: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?
    }

    static func checkForUpdate(force: Bool = false) async -> AppUpdateInfo? {
        guard isEnabled else { return nil }
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        if !force {
            let lastCheck = defaults.double(forKey: lastCheckKey)
            if lastCheck > 0, (now - lastCheck) < cooldownSeconds {
                return nil
            }
        }

        let currentVersion = normalizeVersion(
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
        )

        var request = URLRequest(url: releasesAPIURL)
        request.timeoutInterval = 6
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("GaleryBridge-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            defaults.set(Date().timeIntervalSince1970, forKey: lastCheckKey)

            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            if release.draft == true || release.prerelease == true { return nil }

            let latestVersion = normalizeVersion(release.tag_name)
            guard !latestVersion.isEmpty, isNewerVersion(remote: latestVersion, current: currentVersion) else {
                return nil
            }

            if !force, defaults.string(forKey: dismissedVersionKey) == latestVersion {
                return nil
            }

            let ipaAssetURL = release.assets?
                .first(where: { $0.name.lowercased().hasSuffix(".ipa") })
                .flatMap { URL(string: $0.browser_download_url) }
            let fallbackURL = URL(string: release.html_url)
                ?? URL(string: "https://github.com/Caba314/galerybridge/releases/latest")!

            return AppUpdateInfo(
                id: latestVersion,
                currentVersion: currentVersion,
                latestVersion: latestVersion,
                downloadURL: ipaAssetURL ?? fallbackURL,
                releaseNotes: summarizeNotes(release.body ?? ""),
            )
        } catch {
            return nil
        }
    }

    static func dismissVersion(_ version: String) {
        UserDefaults.standard.set(normalizeVersion(version), forKey: dismissedVersionKey)
    }

    private static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let noPrefix = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        let withoutBuild = noPrefix.components(separatedBy: "+").first ?? noPrefix
        return withoutBuild.components(separatedBy: "-").first ?? withoutBuild
    }

    private static func isNewerVersion(remote: String, current: String) -> Bool {
        let r = normalizeVersion(remote).split(separator: ".").map { Int($0) ?? 0 }
        let c = normalizeVersion(current).split(separator: ".").map { Int($0) ?? 0 }
        let count = max(r.count, c.count)
        for i in 0 ..< count {
            let rv = i < r.count ? r[i] : 0
            let cv = i < c.count ? c[i] : 0
            if rv != cv { return rv > cv }
        }
        return false
    }

    private static func summarizeNotes(_ raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .components(separatedBy: .newlines)
            .map { line -> String in
                var s = line.trimmingCharacters(in: .whitespaces)
                while s.hasPrefix("#") { s.removeFirst() }
                return s.trimmingCharacters(in: .whitespaces)
            }
            .filter { !$0.isEmpty }
            .prefix(4)
        let joined = lines.joined(separator: "\n")
        if joined.count > 240 {
            return String(joined.prefix(237)) + "..."
        }
        return joined
    }
}

private enum DashboardAlert: Identifiable {
    case update(AppUpdateInfo)
    case manualDelete
    case unpair

    var id: String {
        switch self {
        case .update(let info): return "update-\(info.id)"
        case .manualDelete: return "manualDelete"
        case .unpair: return "unpair"
        }
    }
}

struct DashboardView: View {
    @ObservedObject var engine: SyncEngine
    @Environment(\.openURL) private var openURL
    @AppStorage("galerybridge_has_completed_onboarding_v1") private var hasCompletedOnboarding: Bool = false

    @State private var selectedTab: PixelVaultTab = .home
    @State private var showPairingSheet: Bool = false
    @State private var activeAlert: DashboardAlert? = nil

    private var shouldShowOnboarding: Bool {
        engine.credentials == nil
    }

    private var activeAlertTitle: String {
        switch activeAlert {
        case .update(let info):
            return L10n.t(
                "Actualización disponible (v\(info.latestVersion))",
                "Update available (v\(info.latestVersion))",
            )
        case .manualDelete:
            return L10n.t("¿Confirmas que ya están en tu galería?", "Confirm they are in your gallery?")
        case .unpair:
            return L10n.t("Desvincular este iPhone", "Unpair this iPhone")
        case nil:
            return ""
        }
    }

    var body: some View {
        Group {
            if shouldShowOnboarding {
                OnboardingCardsView(engine: engine) { startPairing in
                    if startPairing {
                        showPairingSheet = true
                    }
                }
            } else {
                mainTabView
            }
        }
        .sheet(isPresented: $showPairingSheet) {
            NavigationStack {
                PairingView(engine: engine, showsDismissButton: true)
            }
        }
        .onChange(of: engine.credentials != nil) { _, isPaired in
            if isPaired {
                hasCompletedOnboarding = true
                showPairingSheet = false
            }
        }
    }

    private var mainTabView: some View {
        TabView(selection: $selectedTab) {
            HomeTabView(
                engine: engine,
                onOpenPairing: { showPairingSheet = true },
                onSwitchTab: { selectedTab = $0 },
            )
            .tabItem {
                Label(L10n.t("Inicio", "Home"), systemImage: "house.fill")
            }
            .tag(PixelVaultTab.home)

            ActivityTabView(
                engine: engine,
                onRequestManualDelete: { activeAlert = .manualDelete },
                onOpenPairing: { showPairingSheet = true },
            )
            .tabItem {
                Label(L10n.t("Actividad", "Activity"), systemImage: "clock.arrow.circlepath")
            }
            .badge(engine.pendingCount)
            .tag(PixelVaultTab.activity)

            SettingsTabView(
                engine: engine,
                onRequestUnpair: { activeAlert = .unpair },
            )
            .tabItem {
                Label(L10n.t("Configuración", "Settings"), systemImage: "gearshape.fill")
            }
            .tag(PixelVaultTab.settings)
        }
        .tint(.blue)
        .modifier(AdaptiveSidebarTabStyle())
        .task {
            if let update = await AppUpdateChecker.checkForUpdate(), activeAlert == nil {
                activeAlert = .update(update)
            }
        }
        .alert(
            activeAlertTitle,
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { if !$0 { activeAlert = nil } },
            ),
            presenting: activeAlert,
        ) { alert in
            switch alert {
            case .update(let update):
                Button(L10n.t("Descargar .ipa", "Download .ipa")) {
                    openURL(update.downloadURL)
                    activeAlert = nil
                }
                Button(L10n.t("Más tarde", "Later"), role: .cancel) {
                    AppUpdateChecker.dismissVersion(update.latestVersion)
                    activeAlert = nil
                }
            case .manualDelete:
                let awaitingCount = Set(engine.awaitingGooglePhotosItems.map(\.photoLibraryAssetId)).count
                Button(
                    L10n.t("Eliminar del iPhone (\(awaitingCount))", "Delete from iPhone (\(awaitingCount))"),
                    role: .destructive,
                ) {
                    let ids = engine.awaitingGooglePhotosItems.map(\.assetId)
                    Task { await engine.deleteVerifiedFromIPhone(assetIds: ids) }
                }
                Button(L10n.t("Cancelar", "Cancel"), role: .cancel) {}
            case .unpair:
                Button(L10n.t("Desvincular", "Unpair"), role: .destructive) {
                    engine.unpair()
                }
                Button(L10n.t("Cancelar", "Cancel"), role: .cancel) {}
            }
        } message: { alert in
            switch alert {
            case .update(let update):
                let notesBlock = update.releaseNotes.isEmpty ? "" : "\n\n\(update.releaseNotes)"
                Text(
                    L10n.t(
                        "Hay una nueva versión de GaleryBridge disponible.\nInstalada: v\(update.currentVersion) → Nueva: v\(update.latestVersion)\(notesBlock)\n\nDescarga el archivo .ipa e instálalo desde AltStore o SideStore.",
                        "A new version of GaleryBridge is available.\nInstalled: v\(update.currentVersion) → Latest: v\(update.latestVersion)\(notesBlock)\n\nDownload the .ipa file and install it via AltStore or SideStore.",
                    ),
                )
            case .manualDelete:
                Text(
                    L10n.t(
                        "GaleryBridge no puede confirmar automáticamente la subida desde el Pixel hacia la nube de tu galería. Solo bórralos si ya verificaste en tu galería que están respaldados.",
                        "GaleryBridge cannot automatically confirm the upload from your Pixel to your cloud gallery. Only delete them if you have already verified they are backed up.",
                    ),
                )
            case .unpair:
                Text(
                    L10n.t(
                        "Se eliminará el token guardado en Keychain y tendrás que ingresar un nuevo código desde el Pixel.",
                        "The token saved in Keychain will be removed and you will need to enter a new code from your Pixel.",
                    ),
                )
            }
        }
    }
}

private struct AdaptiveSidebarTabStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.tabViewStyle(.sidebarAdaptable)
        } else {
            content
        }
    }
}

private enum OnboardingPlanChoice: String, CaseIterable, Identifiable {
    case free
    case proMonthly
    case proYearly

    var id: String { rawValue }
}

private struct OnboardingCardItem: Identifiable {
    let id: Int
    let symbol: String
    let accent: Color
    let badge: String
    let title: String
    let subtitle: String
    let bullets: [String]
}

private struct OnboardingCardsView: View {
    @ObservedObject var engine: SyncEngine
    let onFinish: (_ openPairing: Bool) -> Void
    @Environment(\.openURL) private var openURL
    @State private var currentPage: Int = 0
    @State private var selectedPlan: OnboardingPlanChoice = .proYearly
    @State private var awaitingProConfirmation: Bool = false
    @State private var licenseKeyInput: String = ""
    @State private var isVerifyingLicense: Bool = false
    @State private var licenseErrorMessage: String? = nil

    private static let stripeMonthlyURL = URL(string: "https://buy.stripe.com/3cIcN5cjHcep0zE5145EY01")!
    private static let stripeYearlyURL = URL(string: "https://buy.stripe.com/14AbJ11F31zL3LQ8dg5EY00")!
    private static let licenseStatusURL = URL(string: "https://159-54-142-160.sslip.io/v1/license/status")!

    private var hasPhotosPermission: Bool {
        engine.authorizationStatus == .authorized || engine.authorizationStatus == .limited
    }

    private var primaryCTALabel: String {
        switch selectedPlan {
        case .free:
            return L10n.t("Comenzar gratis", "Start for free")
        case .proMonthly:
            return L10n.t("Pagar Pro Mensual ($1.49/mes)", "Pay Pro Monthly ($1.49/mo)")
        case .proYearly:
            return L10n.t("Pagar Pro Anual ($14.99/año)", "Pay Pro Yearly ($14.99/yr)")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("GaleryBridge")
                    .font(.title3.weight(.bold))
                Spacer()
                if currentPage < 4 {
                    Button(L10n.t("Saltar", "Skip")) {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentPage = 4
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .frame(maxWidth: 560)

            TabView(selection: $currentPage) {
                // Card 1: Lossless
                infoCardView(
                    OnboardingCardItem(
                        id: 0,
                        symbol: "photo.on.rectangle.angled",
                        accent: .blue,
                        badge: L10n.t("1 de 5 · Sin pérdida", "1 of 5 · Lossless"),
                        title: L10n.t("Tu galería en calidad 100% original", "Your gallery in 100% original quality"),
                        subtitle: L10n.t(
                            "GaleryBridge transfiere tus fotos y videos directo a tu receptor sin compresión.",
                            "GaleryBridge transfers your photos and videos straight to your receiver with zero compression.",
                        ),
                        bullets: [
                            L10n.t("Conserva resolución, Live Photos, metadatos y formato original.", "Preserves full resolution, Live Photos, metadata, and original format."),
                            L10n.t("Verificación SHA-256 en cada archivo enviado.", "SHA-256 integrity check on every transferred file."),
                            L10n.t("Seguimiento en vivo en la Isla Dinámica y Pantalla Bloqueada.", "Live tracking on Dynamic Island and Lock Screen."),
                        ],
                    ),
                )
                .tag(0)

                // Card 2: Privacy
                infoCardView(
                    OnboardingCardItem(
                        id: 1,
                        symbol: "lock.shield.fill",
                        accent: .indigo,
                        badge: L10n.t("2 de 5 · Privacidad", "2 of 5 · Privacy"),
                        title: L10n.t("Cifrado Zero-Knowledge y control total", "Zero-Knowledge encryption & full control"),
                        subtitle: L10n.t(
                            "Tus archivos nunca se guardan ni pueden verse en servidores de terceros.",
                            "Your files are never stored or readable on third-party servers.",
                        ),
                        bullets: [
                            L10n.t("Conexión TLS con huella verificada y cifrado AES-256-GCM.", "Pinned TLS connection with AES-256-GCM end-to-end encryption."),
                            L10n.t("Sin cuentas obligatorias ni rastreo de tu fototeca.", "No required accounts and zero photo-library tracking."),
                            L10n.t("Tú decides cuándo liberar espacio después de verificar.", "You decide when to free up space after verifying."),
                        ],
                    ),
                )
                .tag(1)

                // Card 3: Interactive Permissions
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 12) {
                            Image(systemName: hasPhotosPermission ? "checkmark.shield.fill" : "hand.raised.fill")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(hasPhotosPermission ? .green : .orange)
                                .frame(width: 56, height: 56)
                                .background(
                                    (hasPhotosPermission ? Color.green : Color.orange).opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous),
                                )

                            Text(L10n.t("3 de 5 · Permisos", "3 of 5 · Permissions"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(hasPhotosPermission ? .green : .orange)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    (hasPhotosPermission ? Color.green : Color.orange).opacity(0.12),
                                    in: Capsule(),
                                )
                        }

                        Text(L10n.t("Permisos para respaldar tu galería", "Permissions to back up your gallery"))
                            .font(.title2.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)

                        Text(L10n.t(
                            "Concede acceso a tu fototeca ahora para detectar tus fotos y videos originales. La red local y la cámara (para escanear QR) se solicitarán al vincular.",
                            "Grant access to your photo library now so we can detect your original photos and videos. Local network and camera (for QR pairing) will be requested when pairing.",
                        ))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                        Divider()

                        HStack(spacing: 12) {
                            Image(systemName: hasPhotosPermission ? "checkmark.circle.fill" : "photo.stack.fill")
                                .font(.title3)
                                .foregroundStyle(hasPhotosPermission ? .green : .blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L10n.t("Fototeca (Fotos y Videos)", "Photo Library (Photos & Videos)"))
                                    .font(.subheadline.weight(.semibold))
                                Text(
                                    hasPhotosPermission
                                        ? L10n.t("Permiso concedido", "Permission granted")
                                        : L10n.t("Necesario para leer tus archivos originales", "Required to read your original media"),
                                )
                                .font(.caption)
                                .foregroundStyle(hasPhotosPermission ? .green : .secondary)
                            }
                            Spacer()
                        }

                        if !hasPhotosPermission {
                            Button {
                                Task {
                                    await engine.requestPhotoAuthorization()
                                }
                            } label: {
                                Text(L10n.t("Conceder acceso a Fotos", "Grant Photos Access"))
                                    .font(.subheadline.weight(.bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                            .buttonStyle(.borderedProminent)
                            .clipShape(Capsule())
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .tag(2)

                // Card 4: Fast Pairing
                infoCardView(
                    OnboardingCardItem(
                        id: 3,
                        symbol: "qrcode.viewfinder",
                        accent: .blue,
                        badge: L10n.t("4 de 5 · Rápido", "4 of 5 · Fast setup"),
                        title: L10n.t("Vincula en segundos", "Pair in seconds"),
                        subtitle: L10n.t(
                            "Escanea el código QR o ingresa el código de 6 dígitos desde tu dispositivo receptor para empezar.",
                            "Scan the QR code or enter the 6-digit code from your receiver device to get started.",
                        ),
                        bullets: [
                            L10n.t("Detección automática en tu red Wi-Fi local.", "Automatic discovery on your local Wi-Fi network."),
                            L10n.t("Compatible con iPhone, iPad, Android y pantallas divididas.", "Designed for iPhone, iPad, Android, and Split View."),
                            L10n.t("Conecta fuera de casa con Relay E2EE o tu propia red Tailscale.", "Connect away from home with E2EE Relay or your own Tailscale network."),
                        ],
                    ),
                )
                .tag(3)

                // Card 5: Interactive Plan Selection & Live Payment Confirmation
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.green)
                                .frame(width: 52, height: 52)
                                .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                            Text(L10n.t("5 de 5 · Elige tu plan", "5 of 5 · Choose your plan"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.green.opacity(0.12), in: Capsule())
                        }

                        Text(L10n.t("Elige cómo quieres empezar", "Choose how you want to start"))
                            .font(.title2.weight(.bold))
                            .fixedSize(horizontal: false, vertical: true)

                        if awaitingProConfirmation {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(L10n.t(
                                    "1. Completa tu pago en Stripe para obtener tu clave Pro (GB-XXXX-XXXX-XXXX).\n2. Activa esa clave una sola vez en tu dispositivo Receptor (Configuración → GaleryBridge Pro).\n3. Toca «Vincular receptor» abajo: tu iPhone/iPad detectará Pro automáticamente sin pedirte ninguna clave aquí.",
                                    "1. Complete checkout in Stripe to get your Pro key (GB-XXXX-XXXX-XXXX).\n2. Activate that key once on your Receiver device (Settings → GaleryBridge Pro).\n3. Tap \"Pair receiver\" below: your iPhone/iPad will automatically detect Pro with no extra key needed here.",
                                ))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                                Button {
                                    onFinish(true)
                                } label: {
                                    Text(L10n.t("Ya activé Pro en mi receptor · Vincular ahora", "Pro is active on my receiver · Pair now"))
                                        .font(.subheadline.weight(.bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.green)
                                .clipShape(Capsule())

                                HStack {
                                    Button(L10n.t("Reabrir Stripe", "Reopen Stripe")) {
                                        openURL(selectedPlan == .proMonthly ? Self.stripeMonthlyURL : Self.stripeYearlyURL)
                                    }
                                    .font(.caption.weight(.semibold))
                                    Spacer()
                                    Button(L10n.t("Cambiar de plan", "Change plan")) {
                                        withAnimation {
                                            awaitingProConfirmation = false
                                            licenseErrorMessage = nil
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text(L10n.t(
                                "La licencia Pro se activa una sola vez en tu dispositivo Receptor y desbloquea automáticamente todos tus iPhones, iPads y Androids vinculados a ese receptor.",
                                "A Pro license is activated once on your Receiver device and automatically unlocks all iPhones, iPads, and Androids paired to it.",
                            ))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                            planOptionRow(
                                plan: .proYearly,
                                title: L10n.t("Pro Anual", "Pro Yearly"),
                                price: L10n.t("$14.99 / año", "$14.99 / yr"),
                                badge: L10n.t("Ahorra 16%", "Save 16%"),
                                detail: L10n.t(
                                    "1 receptor + emisores ilimitados · 24/7 en segundo plano · Máx. 45 GB/mes (expansible con Tailscale) · Sin anuncios",
                                    "1 receiver + unlimited senders · 24/7 background · Max 45 GB/mo (expandable via Tailscale) · Ad-free",
                                ),
                            )

                            planOptionRow(
                                plan: .proMonthly,
                                title: L10n.t("Pro Mensual", "Pro Monthly"),
                                price: L10n.t("$1.49 / mes", "$1.49 / mo"),
                                badge: nil,
                                detail: L10n.t(
                                    "1 receptor + emisores ilimitados · 24/7 en segundo plano · Máx. 45 GB/mes (expansible con Tailscale) · Sin anuncios",
                                    "1 receiver + unlimited senders · 24/7 background · Max 45 GB/mo (expandable via Tailscale) · Ad-free",
                                ),
                            )

                            planOptionRow(
                                plan: .free,
                                title: L10n.t("Plan Gratis", "Free Plan"),
                                price: "$0",
                                badge: nil,
                                detail: L10n.t(
                                    "1 receptor + máx. 2 emisores · Máx. 45 GB/mes · Wi-Fi local con ambos dispositivos abiertos · Con anuncios al abrir",
                                    "1 receiver + max 2 senders · Max 45 GB/mo · Local Wi-Fi while both devices stay open · App-open ads",
                                ),
                            )

                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "info.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.cyan)
                                    .padding(.top, 2)
                                Text(L10n.t(
                                    "Límite de transferencia: máximo 45 GB al mes por usuario (aplica en plan Gratis y Pro). ¿Necesitas transferir más? Con Tailscale puedes expandir el límite mensual sin restricciones.",
                                    "Transfer limit: max 45 GB per month per user (applies to both Free and Pro). Need more? Connect via Tailscale to expand your monthly limit.",
                                ))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }
                    .padding(22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .tag(4)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .frame(maxWidth: 560)

            VStack(spacing: 10) {
                if currentPage < 4 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentPage += 1
                        }
                    } label: {
                        Text(L10n.t("Siguiente", "Next"))
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                } else if !awaitingProConfirmation {
                    Button {
                        switch selectedPlan {
                        case .free:
                            onFinish(true)
                        case .proMonthly:
                            openURL(Self.stripeMonthlyURL)
                            withAnimation {
                                awaitingProConfirmation = true
                                licenseErrorMessage = nil
                            }
                        case .proYearly:
                            openURL(Self.stripeYearlyURL)
                            withAnimation {
                                awaitingProConfirmation = true
                                licenseErrorMessage = nil
                            }
                        }
                    } label: {
                        Text(primaryCTALabel)
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(selectedPlan == .free ? .blue : .green)
                    .clipShape(Capsule())

                    Button(L10n.t("Ya tengo Pro en mi receptor · Vincular", "Pro is already on my receiver · Pair")) {
                        onFinish(true)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                }

                if currentPage == 4 {
                    HStack(spacing: 6) {
                        Link(
                            L10n.t("Términos de Servicio", "Terms of Service"),
                            destination: URL(string: "https://caba314.github.io/galerybridge/terms.html")!,
                        )
                        Text("·").foregroundStyle(.secondary)
                        Link(
                            L10n.t("Política de Privacidad", "Privacy Policy"),
                            destination: URL(string: "https://caba314.github.io/galerybridge/privacy.html")!,
                        )
                    }
                    .font(.caption)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 22)
            .frame(maxWidth: 560)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
    }

    private static func persistentDeviceId() -> String {
        let account = "galerybridge_device_install_id"
        let service = "com.galerybridge.device"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let existing = String(data: data, encoding: .utf8),
           !existing.isEmpty {
            return existing
        }
        let fresh = "ios-" + UUID().uuidString.lowercased()
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(fresh.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
        return fresh
    }

    private func verifyProLicenseAndContinue() async {
        let key = licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard key.hasPrefix("GB-"), key.count >= 12 else {
            licenseErrorMessage = L10n.t(
                "Ingresa una clave válida con formato GB-XXXX-XXXX-XXXX.",
                "Enter a valid key in format GB-XXXX-XXXX-XXXX.",
            )
            return
        }
        isVerifyingLicense = true
        licenseErrorMessage = nil
        defer { isVerifyingLicense = false }

        var request = URLRequest(url: Self.licenseStatusURL)
        request.timeoutInterval = 8
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.persistentDeviceId(), forHTTPHeaderField: "X-Device-ID")
        let deviceType = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        request.setValue(deviceType, forHTTPHeaderField: "X-Device-Type")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                licenseErrorMessage = L10n.t("Respuesta inválida del servidor.", "Invalid server response.")
                return
            }
            let jsonObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let errCode = jsonObj?["error"] as? String ?? ""

            if http.statusCode == 403 && errCode == "trial_already_used" {
                licenseErrorMessage = L10n.t(
                    "Este dispositivo ya usó su prueba gratuita de 30 días. Para continuar con Pro, activa una suscripción de pago.",
                    "This device has already used its 30-day free trial. To continue with Pro, please activate a paid subscription.",
                )
                return
            }
            if http.statusCode == 403 && errCode == "device_limit_reached" {
                licenseErrorMessage = L10n.t(
                    "Esta licencia alcanzó el límite máximo de 5 dispositivos vinculados.",
                    "This license has reached the maximum limit of 5 linked devices.",
                )
                return
            }
            if http.statusCode == 403 && errCode == "device_category_limit_reached" {
                licenseErrorMessage = L10n.t(
                    "Esta licencia ya tiene 2 dispositivos de este mismo tipo (máximo 2 iPhones, 2 iPads/tablets o 2 teléfonos Android).",
                    "This license already has 2 devices of this same type (max 2 iPhones, 2 iPads/tablets, or 2 Android phones).",
                )
                return
            }
            if http.statusCode == 403 && errCode == "license_already_in_use" {
                licenseErrorMessage = L10n.t(
                    "Esta licencia ya está vinculada a otro dispositivo.",
                    "This license key is already bound to another device.",
                )
                return
            }
            guard http.statusCode == 200 else {
                licenseErrorMessage = L10n.t(
                    "No se pudo confirmar el pago. Verifica que el pago en Stripe haya finalizado y que tu clave sea correcta.",
                    "Could not verify payment. Make sure Stripe checkout completed and your key is correct.",
                )
                return
            }
            if let active = jsonObj?["active"] as? Bool, !active {
                licenseErrorMessage = L10n.t(
                    "Esta licencia no está activa o venció.",
                    "This license is inactive or expired.",
                )
                return
            }
            UserDefaults.standard.set(key, forKey: "galerybridge_verified_pro_license_key")
            onFinish(true)
        } catch {
            licenseErrorMessage = L10n.t(
                "Error de conexión al verificar el pago. Comprueba tu internet e inténtalo de nuevo.",
                "Connection error while verifying payment. Check your internet and try again.",
            )
        }
    }

    private func infoCardView(_ card: OnboardingCardItem) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: card.symbol)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(card.accent)
                        .frame(width: 56, height: 56)
                        .background(card.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    Text(card.badge)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(card.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(card.accent.opacity(0.12), in: Capsule())
                }

                Text(card.title)
                    .font(.title2.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)

                Text(card.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                VStack(alignment: .leading, spacing: 12) {
                    ForEach(card.bullets, id: \.self) { bullet in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(card.accent)
                                .padding(.top, 2)
                            Text(bullet)
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.appSubtleFill, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    private func planOptionRow(
        plan: OnboardingPlanChoice,
        title: String,
        price: String,
        badge: String?,
        detail: String,
    ) -> some View {
        let isSelected = selectedPlan == plan
        let tint: Color = plan == .free ? .blue : .green
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedPlan = plan
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? tint : .secondary)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.green, in: Capsule())
                        }
                        Spacer()
                        Text(price)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(isSelected ? tint : .primary)
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? tint.opacity(0.12) : Color.appBackground.opacity(0.65),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(isSelected ? tint : Color.appSubtleStroke, lineWidth: isSelected ? 1.8 : 1),
            )
        }
        .buttonStyle(.plain)
    }
}
