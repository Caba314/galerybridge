import Photos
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
        !hasCompletedOnboarding && engine.credentials == nil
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
                OnboardingCardsView { startPairing in
                    hasCompletedOnboarding = true
                    if startPairing {
                        showPairingSheet = true
                    }
                }
            } else {
                mainTabView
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
        .sheet(isPresented: $showPairingSheet) {
            NavigationStack {
                PairingView(engine: engine, showsDismissButton: true)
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
    let onFinish: (_ openPairing: Bool) -> Void
    @State private var currentPage: Int = 0

    private var cards: [OnboardingCardItem] {
        [
            OnboardingCardItem(
                id: 0,
                symbol: "photo.on.rectangle.angled",
                accent: .blue,
                badge: L10n.t("1 de 4 · Sin pérdida", "1 of 4 · Lossless"),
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
            OnboardingCardItem(
                id: 1,
                symbol: "wifi.circle.fill",
                accent: .green,
                badge: L10n.t("2 de 4 · Gratis o Pro", "2 of 4 · Free or Pro"),
                title: L10n.t("Wi-Fi local gratis o respaldo Pro 24/7", "Free local Wi-Fi or 24/7 Pro backup"),
                subtitle: L10n.t(
                    "Elige cómo quieres sincronizar tu galería según tus necesidades.",
                    "Choose how you want to sync your gallery based on your needs.",
                ),
                bullets: [
                    L10n.t("Plan Gratis: Wi-Fi local ilimitado con ambos dispositivos abiertos.", "Free Plan: unlimited local Wi-Fi while both devices stay awake."),
                    L10n.t("Plan Pro: respaldo automático 24/7 en segundo plano y sin anuncios.", "Pro Plan: automatic 24/7 background backup with zero ads."),
                    L10n.t("Fuera de casa con Relay E2EE incluido o tu propia red Tailscale.", "Away from home via built-in E2EE Relay or your own Tailscale network."),
                ],
            ),
            OnboardingCardItem(
                id: 2,
                symbol: "lock.shield.fill",
                accent: .indigo,
                badge: L10n.t("3 de 4 · Privacidad", "3 of 4 · Privacy"),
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
            OnboardingCardItem(
                id: 3,
                symbol: "qrcode.viewfinder",
                accent: .blue,
                badge: L10n.t("4 de 4 · Listo", "4 of 4 · Ready"),
                title: L10n.t("Vincula en segundos", "Pair in seconds"),
                subtitle: L10n.t(
                    "Escanea el código QR o ingresa el código de 6 dígitos desde tu dispositivo receptor para empezar.",
                    "Scan the QR code or enter the 6-digit code from your receiver device to get started.",
                ),
                bullets: [
                    L10n.t("Detección automática en tu red Wi-Fi local.", "Automatic discovery on your local Wi-Fi network."),
                    L10n.t("Compatible con iPhone, iPad y pantallas divididas.", "Designed for iPhone, iPad, and Split View."),
                ],
            ),
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("GaleryBridge")
                    .font(.title3.weight(.bold))
                Spacer()
                if currentPage < cards.count - 1 {
                    Button(L10n.t("Saltar", "Skip")) {
                        onFinish(false)
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .frame(maxWidth: 560)

            TabView(selection: $currentPage) {
                ForEach(cards) { card in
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
                    .tag(card.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .frame(maxWidth: 560)

            VStack(spacing: 12) {
                if currentPage < cards.count - 1 {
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
                } else {
                    Button {
                        onFinish(true)
                    } label: {
                        Text(L10n.t("Comenzar y vincular", "Get Started & Pair"))
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())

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
            .padding(.bottom, 24)
            .frame(maxWidth: 560)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
    }
}
