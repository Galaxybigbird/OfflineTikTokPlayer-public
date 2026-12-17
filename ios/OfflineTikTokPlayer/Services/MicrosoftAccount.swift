import Foundation
import MSAL
import UIKit
import Observation
import PlayerCore

@MainActor @Observable
final class MicrosoftAccount {
    var clientID: String {
        didSet {
            guard clientID != oldValue else { return }
            UserDefaults.standard.set(clientID, forKey: "microsoftClientID")
            UserDefaults.standard.removeObject(forKey: "microsoftAccountID")
            application = nil; username = nil
            tokenGeneration &+= 1
            cachedToken = nil; tokenTask = nil
        }
    }
    private(set) var username: String?
    private var application: MSALPublicClientApplication?
    @ObservationIgnored private var cachedToken: (accountID: String, accessToken: String, expiresAt: Date)?
    @ObservationIgnored private var tokenTask: Task<String, Error>?
    @ObservationIgnored private var tokenGeneration: UInt64 = 0
    private let scopes = ["Files.ReadWrite.AppFolder"]
    var hasSavedConnection: Bool { UserDefaults.standard.string(forKey: "microsoftAccountID") != nil }

    init() {
        let bundledID = Bundle.main.object(forInfoDictionaryKey: "MicrosoftClientID") as? String
        clientID = UserDefaults.standard.string(forKey: "microsoftClientID") ?? bundledID ?? ""
    }

    private func app() throws -> MSALPublicClientApplication {
        if let application { return application }
        guard UUID(uuidString: clientID) != nil else { throw AppError.message("Enter the Microsoft application ID from your private app registration.") }
        let authority = try MSALAADAuthority(url: URL(string: "https://login.microsoftonline.com/consumers")!)
        let config = MSALPublicClientApplicationConfig(clientId: clientID,
            redirectUri: "msauth.dev.galaxybigbird.OfflineTikTokPlayer://auth", authority: authority)
        config.cacheConfig.keychainSharingGroup = "com.microsoft.adalcache"
        let result = try MSALPublicClientApplication(configuration: config)
        application = result
        return result
    }

    func connect() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.windows.first(where: \.isKeyWindow)?.rootViewController else {
            throw AppError.message("Open the app before signing in.")
        }
        while let presented = presenter.presentedViewController { presenter = presented }
        let web = MSALWebviewParameters(authPresentationViewController: presenter)
        let params = MSALInteractiveTokenParameters(scopes: scopes, webviewParameters: web)
        params.promptType = .selectAccount
        let result: MSALResult = try await withCheckedThrowingContinuation { continuation in
            let once = OneShotMSALContinuation(continuation)
            do {
                try app().acquireToken(with: params) { result, error in
                    if let result { once.resume(returning: result) }
                    else { once.resume(throwing: error ?? AppError.message("Microsoft sign-in did not finish.")) }
                }
            } catch { once.resume(throwing: error) }
        }
        guard let identifier = result.account.identifier, !identifier.isEmpty else {
            throw AppError.message("Microsoft did not provide an account identity. Try signing in again.")
        }
        username = result.account.username
        UserDefaults.standard.set(identifier, forKey: "microsoftAccountID")
        tokenGeneration &+= 1
        cachedToken = (identifier, result.accessToken, result.expiresOn ?? Date().addingTimeInterval(1800))
        tokenTask = nil
    }

    func token(forceRefresh: Bool = false) async throws -> String {
        let savedID = UserDefaults.standard.string(forKey: "microsoftAccountID")
        if !forceRefresh, let cached = cachedToken,
           savedID == nil || cached.accountID == savedID,
           cached.expiresAt > Date().addingTimeInterval(120) {
            return cached.accessToken
        }
        if !forceRefresh, let inFlight = tokenTask {
            return try await inFlight.value
        }
        if forceRefresh {
            tokenGeneration &+= 1
            cachedToken = nil
            tokenTask = nil
        }
        let capturedGeneration = tokenGeneration
        let task = Task<String, Error> { @MainActor [self] in
            let client = try app()
            let accounts = try client.allAccounts()
            let currentSavedID = UserDefaults.standard.string(forKey: "microsoftAccountID")
            let selected: String?
            do {
                selected = try CloudAccountSelection.resolve(selectedID: currentSavedID,
                                                             availableIDs: accounts.map(\.identifier))
            } catch { throw AppError.message("Choose your Microsoft account again in Settings before connecting to your cloud library.") }
            guard let selected, let account = accounts.first(where: { $0.identifier == selected }) else {
                throw AppError.message("Connect your Microsoft account in Settings. Offline copies are still available.")
            }
            let params = MSALSilentTokenParameters(scopes: scopes, account: account)
            params.forceRefresh = forceRefresh
            let result: MSALResult = try await withCheckedThrowingContinuation { continuation in
                let once = OneShotMSALContinuation(continuation)
                client.acquireTokenSilent(with: params) { result, error in
                    if let result { once.resume(returning: result) }
                    else { once.resume(throwing: error ?? AppError.message("Sign in to Microsoft again to refresh your cloud library.")) }
                }
            }
            if username != result.account.username { username = result.account.username }
            if currentSavedID != selected { UserDefaults.standard.set(selected, forKey: "microsoftAccountID") }
            if tokenGeneration == capturedGeneration {
                cachedToken = (selected, result.accessToken, result.expiresOn ?? Date().addingTimeInterval(1800))
            }
            return result.accessToken
        }
        if !forceRefresh { tokenTask = task }
        defer { if !forceRefresh, tokenTask == task { tokenTask = nil } }
        return try await task.value
    }
}

enum AppError: Error, LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): return text } }
}

private final class OneShotMSALContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MSALResult, Error>?

    init(_ continuation: CheckedContinuation<MSALResult, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: MSALResult) {
        lock.lock()
        let active = continuation
        continuation = nil
        lock.unlock()
        active?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let active = continuation
        continuation = nil
        lock.unlock()
        active?.resume(throwing: error)
    }
}
