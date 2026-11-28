import AuthenticationServices
import CryptoKit
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// "Sign in with a passkey": the server's sign-in page in the system's
/// secure browser sheet (ASWebAuthenticationSession), where Safari's and
/// iCloud Keychain's passkeys work. No passkey ever touches the app.
///
///   1. the app makes a one-time verifier and sends only its SHA-256
///      ("challenge") to /app/pair;
///   2. you sign in there (passkey, or password + code) and press Approve;
///   3. the page opens homeserver://pair?ticket=…, which only this sheet
///      receives;
///   4. the app redeems ticket + verifier at /api/v1/auth/app/enroll with its
///      new Secure Enclave keys. A ticket lasts 2 minutes, works once, and is
///      useless without the verifier, which never left the app.
@MainActor
final class WebSignIn {
    static let callbackScheme = "homeserver"

    struct PKCE {
        let verifier: String
        let challenge: String

        init() {
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            verifier = Self.b64url(Data(bytes))
            challenge = Self.b64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        }

        static func b64url(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
    }

    private var session: ASWebAuthenticationSession?
    private var anchor: AnchorProvider?

    /// Opens the page and returns the ticket from the callback.
    func run(base: URL, pkce: PKCE, deviceName: String) async throws -> String {
        var c = URLComponents(url: base.appending(path: "app/pair"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "challenge", value: pkce.challenge),
                        URLQueryItem(name: "name", value: deviceName),
                        URLQueryItem(name: "platform", value: Platform.name)]
        guard let url = c.url else { throw AppError.message("The server address isn't valid.") }

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { url, error in
                if let url { cont.resume(returning: url); return }
                if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    cont.resume(throwing: UserCancelled())
                } else {
                    cont.resume(throwing: AppError.message(error?.localizedDescription ?? "The sign-in page closed."))
                }
            }
            // Share Safari's sign-in state and passkeys: that's the point.
            s.prefersEphemeralWebBrowserSession = false
            #if os(macOS)
            let a = AnchorProvider(NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor())
            #else
            let a = AnchorProvider(IOSPresenter.window ?? ASPresentationAnchor())
            #endif
            s.presentationContextProvider = a
            anchor = a
            session = s
            if !s.start() {
                cont.resume(throwing: AppError.message("Couldn't open the sign-in page."))
            }
        }
        session = nil
        anchor = nil

        let q = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if q.first(where: { $0.name == "error" })?.value == "cancelled" { throw UserCancelled() }
        guard let ticket = q.first(where: { $0.name == "ticket" })?.value, !ticket.isEmpty else {
            throw AppError.message("The server didn't send a sign-in ticket. Try again.")
        }
        return ticket
    }
}

/// The window the sheet attaches to, picked on the main thread up front, so
/// the delegate call needs no actor hop.
private final class AnchorProvider: NSObject, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    let window: ASPresentationAnchor
    init(_ w: ASPresentationAnchor) { window = w }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
