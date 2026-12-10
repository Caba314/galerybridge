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

    private init() {}

    func isProActive(credentials: PairingCredentials?) -> Bool {
        guard let creds = credentials else { return false }
        let relay = creds.relayBaseUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !relay.isEmpty && !(creds.e2eeKeyHex?.isEmpty ?? true)
    }

    func maybeShowAppOpenAd(credentials: PairingCredentials?) {
        guard !isProActive(credentials: credentials) else { return }

        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: lastShownKey)
        guard now - last >= minIntervalSeconds else { return }

        #if canImport(GoogleMobileAds)
        if !sdkStarted {
            sdkStarted = true
            MobileAds.shared.start()
        }
        AppOpenAd.load(with: Self.appOpenAdUnitId, request: Request()) { [weak self] ad, error in
            guard let self, error == nil, let ad else { return }
            Task { @MainActor in
                guard !self.isProActive(credentials: credentials),
                      let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                      let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController else {
                    return
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: self.lastShownKey)
                ad.present(from: root)
            }
        }
        #endif
    }
}
