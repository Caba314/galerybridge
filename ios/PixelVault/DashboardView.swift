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
                Label("Inicio", systemImage: "house.fill")
            }
            .tag(PixelVaultTab.home)

            ActivityTabView(
                engine: engine,
                onRequestManualDelete: { showManualDeleteConfirm = true },
                onOpenPairing: { showPairingSheet = true },
            )
            .tabItem {
                Label("Actividad", systemImage: "clock.arrow.circlepath")
            }
            .badge(engine.pendingCount)
            .tag(PixelVaultTab.activity)

            SettingsTabView(
                engine: engine,
                onRequestUnpair: { showUnpairConfirm = true },
            )
            .tabItem {
                Label("Configuración", systemImage: "gearshape.fill")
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
            "¿Confirmas que ya están en tu galería?",
            isPresented: $showManualDeleteConfirm,
        ) {
            Button(
                "Eliminar del iPhone (\(Set(engine.awaitingGooglePhotosItems.map(\.photoLibraryAssetId)).count))",
                role: .destructive,
            ) {
                let ids = engine.awaitingGooglePhotosItems.map(\.assetId)
                Task { await engine.deleteVerifiedFromIPhone(assetIds: ids) }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text(
                "GaleryBridge no puede confirmar automáticamente la subida desde el Pixel hacia la nube de tu galería. Solo bórralos si ya verificaste en tu galería que están respaldados.",
            )
        }
        .alert(
            "Desvincular este iPhone",
            isPresented: $showUnpairConfirm,
        ) {
            Button("Desvincular", role: .destructive) {
                engine.unpair()
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se eliminará el token guardado en Keychain y tendrás que ingresar un nuevo código desde el Pixel.")
        }
    }
}
