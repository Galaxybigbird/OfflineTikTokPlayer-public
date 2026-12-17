import SwiftUI
import MSAL

@main
struct OfflineTikTokPlayerApp: App {
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView().environment(model).preferredColorScheme(.dark)
                .tint(.cyan)
                .task(id: scenePhase == .active && model.network.isConnected) {
                    guard scenePhase == .active, model.network.isConnected else { return }
                    while !Task.isCancelled {
                        if model.account.hasSavedConnection {
                            await model.library.refresh(silently: true)
                        }
                        do { try await Task.sleep(for: .seconds(180)) } catch { return }
                    }
                }
                .onOpenURL { url in _ = MSALPublicClientApplication.handleMSALResponse(url, sourceApplication: nil) }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.playback.enteredForeground() }
                }
        }
    }
}

@MainActor
final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    private static weak var downloads: OfflineDownloads?
    private static var pendingCompletion: (() -> Void)?

    static func attach(_ manager: OfflineDownloads) {
        downloads = manager
        if let pendingCompletion {
            let pending = pendingCompletion
            self.pendingCompletion = nil
            chainCompletion(pending, onto: manager)
        }
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == OfflineDownloads.sessionIdentifier else { completionHandler(); return }
        if let manager = Self.downloads { Self.chainCompletion(completionHandler, onto: manager) }
        else if let existing = Self.pendingCompletion {
            Self.pendingCompletion = { existing(); completionHandler() }
        } else {
            Self.pendingCompletion = completionHandler
        }
    }

    private static func chainCompletion(_ next: @escaping () -> Void, onto manager: OfflineDownloads) {
        if let existing = manager.backgroundCompletion {
            manager.backgroundCompletion = { existing(); next() }
        } else {
            manager.backgroundCompletion = next
        }
    }
}
