import Foundation

#if canImport(GoogleMobileAds)
import GoogleMobileAds
import UIKit
#endif

/// Coordinates the optional Free-tier Google AdMob App Open Ad on iOS.
///
/// Policy & privacy compliance:
/// - Only runs for Free-tier users; Pro users (valid GB- license or master Relay token) never initialize ads.
/// - Only eligible on app open (NEVER on app exit), throttled to at most once every 30 minutes.
/// - Automatically activates when the `GoogleMobileAds` Swift Package is linked in Xcode for App Store builds.
@MainActor
final class AdGateController {
    static let shared = AdGateController()

    static let appId = "ca-app-pub-7554499920099394~9529459825"
    static let appOpenAdUnitId = "ca-app-pub-7554499920099394/5678999673"

    private let lastShownKey = "galerybridge_last_app_open_ad_ts"
    private let minIntervalSeconds: TimeInterval = 30 * 60
    private var sdkStarted = false
    private var sdkReady = false
    private var isLoadingAd = false

    private init() {}

    func isProActive(credentials: PairingCredentials?) -> Bool {
        guard let creds = credentials else { return false }
        return creds.isProPlanActive
    }

    func maybeShowAppOpenAd(credentials: PairingCredentials?) {
        guard let creds = credentials, !isProActive(credentials: creds) else { return }

        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: lastShownKey)
        guard now - last >= minIntervalSeconds else { return }

        #if canImport(GoogleMobileAds)
        guard !isLoadingAd else { return }
        if sdkReady {
            loadAndPresentAppOpenAd()
            return
        }
        guard !sdkStarted else { return }
        sdkStarted = true
        MobileAds.shared.start { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sdkReady = true
                guard let currentCreds = SyncEngine.shared.credentials,
                      !self.isProActive(credentials: currentCreds) else {
                    return
                }
                let elapsed = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: self.lastShownKey)
                guard elapsed >= self.minIntervalSeconds else { return }
                self.loadAndPresentAppOpenAd()
            }
        }
        #endif
    }

    #if canImport(GoogleMobileAds)
    private func loadAndPresentAppOpenAd() {
        guard !isLoadingAd else { return }
        isLoadingAd = true
        AppOpenAd.load(with: Self.appOpenAdUnitId, request: Request()) { [weak self] ad, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLoadingAd = false
                guard error == nil, let ad else { return }
                guard let currentCreds = SyncEngine.shared.credentials,
                      !self.isProActive(credentials: currentCreds),
                      let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene
                          ?? (UIApplication.shared.connectedScenes.first as? UIWindowScene),
                      let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController,
                      root.presentedViewController == nil else {
                    return
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: self.lastShownKey)
                ad.present(from: root)
            }
        }
    }
    #endif
}
