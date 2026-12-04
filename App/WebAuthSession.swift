import AuthenticationServices
import Foundation

#if os(macOS)
    import AppKit
#elseif canImport(UIKit)
    import UIKit
#endif

/// Runs an OAuth 2.0 browser authorisation flow using `ASWebAuthenticationSession` on iOS and macOS.
@MainActor
final class WebAuthSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let authSession = ASWebAuthenticationSession(
                url: url,
                callback: .customScheme(callbackScheme)
            ) { @Sendable [weak self] callbackURL, error in
                // `@Sendable` keeps this closure off the main actor: on macOS AuthenticationServices calls it on an
                // XPC reply queue, and an inferred `@MainActor` closure traps there (dispatch_assert_queue).
                Task { @MainActor in self?.session = nil }
                if let error {
                    continuation.resume(throwing: error)
                } else if let callbackURL {
                    continuation.resume(returning: callbackURL)
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
            authSession.presentationContextProvider = self
            authSession.prefersEphemeralWebBrowserSession = false
            self.session = authSession
            if !authSession.start() {
                self.session = nil
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
            return NSApplication.shared.keyWindow
                ?? NSApplication.shared.windows.first
                ?? ASPresentationAnchor()
        #elseif canImport(UIKit)
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            if let window = activeScene?.keyWindow ?? activeScene?.windows.first {
                return window
            }
            if let activeScene {
                return UIWindow(windowScene: activeScene)
            }
            preconditionFailure("No UIWindowScene available for OAuth sign-in")
        #endif
    }
}
