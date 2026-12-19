import BackgroundTasks
import SwiftUI
import UIKit

private enum BackgroundTaskRegistrar {
    private static var didRegister = false

    static func registerIfNeeded() {
        guard !didRegister else { return }
        didRegister = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundTransferCoordinator.bgProcessingTaskIdentifier,
            using: nil,
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await SyncEngine.shared.runBackgroundProcessingTask(processingTask)
            }
        }
    }
}

final class PixelVaultAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil,
    ) -> Bool {
        _ = SyncEngine.shared
        _ = BackgroundTransferCoordinator.shared
        BackgroundTaskRegistrar.registerIfNeeded()
        BackupTriggerBridge.shared.registerBackgroundHandler {
            await SyncEngine.shared.triggerSilentBackgroundBackupFromWidget()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void,
    ) {
        guard identifier == BackgroundTransferCoordinator.sessionIdentifier else {
            completionHandler()
            return
        }
        _ = SyncEngine.shared
        BackgroundTransferCoordinator.shared.attachSystemCompletionHandler { @Sendable in
            DispatchQueue.main.async {
                completionHandler()
            }
        }
    }
}

@main
struct PixelVaultApp: App {
    @UIApplicationDelegateAdaptor(PixelVaultAppDelegate.self) private var appDelegate
    @ObservedObject private var syncEngine = SyncEngine.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        BackgroundTaskRegistrar.registerIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            DashboardView(engine: syncEngine)
                .task {
                    BackupTriggerBridge.shared.registerHandler {
                        await syncEngine.triggerBackupFromWidget()
                    }
                    await syncEngine.onAppActive()
                    if let creds = syncEngine.credentials {
                        AdGateController.shared.maybeShowAppOpenAd(credentials: creds)
                    }
                }
                .onOpenURL { url in
                    guard (url.scheme?.lowercased() == "galerybridge" || url.scheme?.lowercased() == "pixelvault") else { return }
                    let action = url.host?.lowercased() ?? ""
                    if action == "pair" {
                        Task {
                            _ = await syncEngine.pairFromQrURL(url)
                        }
                    } else {
                        Task {
                            await syncEngine.triggerBackupFromWidget()
                        }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    switch newPhase {
                    case .active:
                        Task {
                            await syncEngine.onAppActive()
                            if let creds = syncEngine.credentials {
                                AdGateController.shared.maybeShowAppOpenAd(credentials: creds)
                            }
                        }
                    case .background:
                        Task {
                            await syncEngine.onAppBackground()
                        }
                    default:
                        break
                    }
                }
        }
    }
}
