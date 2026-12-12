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

    @State private var selectedTab: PixelVaultTab = .home
    @State private var showPairingSheet: Bool = false
    @State private var activeAlert: DashboardAlert? = nil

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
