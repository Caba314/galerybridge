import Photos
import SwiftUI

struct DashboardView: View {
    @ObservedObject var engine: SyncEngine

    @State private var selectedTab: PixelVaultTab = .home
    @State private var showPairingSheet: Bool = false
    @State private var showManualDeleteConfirm: Bool = false
    @State private var showUnpairConfirm: Bool = false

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
                onRequestManualDelete: { showManualDeleteConfirm = true },
                onOpenPairing: { showPairingSheet = true },
            )
            .tabItem {
                Label(L10n.t("Actividad", "Activity"), systemImage: "clock.arrow.circlepath")
            }
            .badge(engine.pendingCount)
            .tag(PixelVaultTab.activity)

            SettingsTabView(
                engine: engine,
                onRequestUnpair: { showUnpairConfirm = true },
            )
            .tabItem {
                Label(L10n.t("Configuración", "Settings"), systemImage: "gearshape.fill")
            }
            .tag(PixelVaultTab.settings)
        }
        .tint(.blue)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showPairingSheet) {
            NavigationStack {
                PairingView(engine: engine, showsDismissButton: true)
            }
            .preferredColorScheme(.dark)
        }
        .alert(
            L10n.t("¿Confirmas que ya están en tu galería?", "Confirm they are in your gallery?"),
            isPresented: $showManualDeleteConfirm,
        ) {
            let awaitingCount = Set(engine.awaitingGooglePhotosItems.map(\.photoLibraryAssetId)).count
            Button(
                L10n.t("Eliminar del iPhone (\(awaitingCount))", "Delete from iPhone (\(awaitingCount))"),
                role: .destructive,
            ) {
                let ids = engine.awaitingGooglePhotosItems.map(\.assetId)
                Task { await engine.deleteVerifiedFromIPhone(assetIds: ids) }
            }
            Button(L10n.t("Cancelar", "Cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.t(
                    "GaleryBridge no puede confirmar automáticamente la subida desde el Pixel hacia la nube de tu galería. Solo bórralos si ya verificaste en tu galería que están respaldados.",
                    "GaleryBridge cannot automatically confirm the upload from your Pixel to your cloud gallery. Only delete them if you have already verified they are backed up.",
                ),
            )
        }
        .alert(
            L10n.t("Desvincular este iPhone", "Unpair this iPhone"),
            isPresented: $showUnpairConfirm,
        ) {
            Button(L10n.t("Desvincular", "Unpair"), role: .destructive) {
                engine.unpair()
            }
            Button(L10n.t("Cancelar", "Cancel"), role: .cancel) {}
        } message: {
            Text(
                L10n.t(
                    "Se eliminará el token guardado en Keychain y tendrás que ingresar un nuevo código desde el Pixel.",
                    "The token saved in Keychain will be removed and you will need to enter a new code from your Pixel.",
                ),
            )
        }
    }
}
