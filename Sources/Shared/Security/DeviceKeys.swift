import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The app's two P-256 keys (see the server's apptokens.py).
///
///   device key   signs token refreshes; usable while the Mac is unlocked.
///   confirm key  signs "confirm it's you"; Touch ID (or the Mac's password)
///                every single time.
///
/// On a Mac with a Secure Enclave (every Apple-silicon Mac, Intel Macs with a
/// T2) the private keys are created inside it and can't leave it — what the
/// keychain stores is an encrypted handle only that chip can use. Without one
/// the app falls back to software keys in the keychain and says so.
enum DeviceKeys {
    private static let deviceAccount = "device-key"
    private static let confirmAccount = "confirm-key"
    private static let kindAccount = "key-kind"

    enum Kind: String { case secureEnclave = "se", software = "sw" }

    static var kind: Kind? {
        guard let d = Keychain.get(kindAccount), let s = String(data: d, encoding: .utf8) else { return nil }
        return Kind(rawValue: s)
    }

    static var exist: Bool { Keychain.get(deviceAccount) != nil && Keychain.get(confirmAccount) != nil }

    /// Make a fresh pair (forgetting any old one). Returns the two public keys
    /// in X9.63 form, base64, ready for /auth/app/enroll.
    static func create() throws -> (device: String, confirm: String) {
        forget()
        if SecureEnclave.isAvailable {
            var err: Unmanaged<CFError>?
            guard let plain = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                              [.privateKeyUsage], &err),
                  let bio = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                            [.privateKeyUsage, .userPresence], &err) else {
                throw err!.takeRetainedValue() as Error
            }
            let dk = try SecureEnclave.P256.Signing.PrivateKey(accessControl: plain)
            let ck = try SecureEnclave.P256.Signing.PrivateKey(accessControl: bio)
            try Keychain.set(dk.dataRepresentation, for: deviceAccount)
            try Keychain.set(ck.dataRepresentation, for: confirmAccount)
            try Keychain.set(Data(Kind.secureEnclave.rawValue.utf8), for: kindAccount)
            return (dk.publicKey.x963Representation.base64EncodedString(),
                    ck.publicKey.x963Representation.base64EncodedString())
        }
        let dk = P256.Signing.PrivateKey()
        let ck = P256.Signing.PrivateKey()
        try Keychain.set(dk.rawRepresentation, for: deviceAccount)
        try Keychain.set(ck.rawRepresentation, for: confirmAccount)
        try Keychain.set(Data(Kind.software.rawValue.utf8), for: kindAccount)
        return (dk.publicKey.x963Representation.base64EncodedString(),
                ck.publicKey.x963Representation.base64EncodedString())
    }

    /// `HomeServer --self-test`: can this Mac make, use and reload Secure
    /// Enclave keys, and keep data in the keychain? Touches no real keys.
    static func selfTest() -> String {
        var lines: [String] = []
        do {
            try Keychain.set(Data("ok".utf8), for: "self-test")
            lines.append(Keychain.get("self-test") == Data("ok".utf8) ? "keychain: OK" : "keychain: FAILED (read back)")
            Keychain.delete("self-test")
        } catch { lines.append("keychain: FAILED (\(error.localizedDescription))") }
        guard SecureEnclave.isAvailable else {
            lines.append("secure enclave: not available — the app will use software keys")
            return lines.joined(separator: "\n")
        }
        do {
            var err: Unmanaged<CFError>?
            guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           [.privateKeyUsage], &err) else {
                throw err!.takeRetainedValue() as Error
            }
            let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
            let msg = Data("hsnk self-test".utf8)
            let sig = try k.signature(for: msg)
            let again = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: k.dataRepresentation)
            let ok = k.publicKey.isValidSignature(sig, for: msg)
                && again.publicKey.x963Representation == k.publicKey.x963Representation
                && k.publicKey.x963Representation.count == 65
            lines.append(ok ? "secure enclave: OK (create, sign, verify, reload)" : "secure enclave: FAILED (verify)")
        } catch {
            lines.append("secure enclave: FAILED (\(error.localizedDescription))")
        }
        return lines.joined(separator: "\n")
    }

    static func forget() {
        Keychain.delete(deviceAccount)
        Keychain.delete(confirmAccount)
        Keychain.delete(kindAccount)
    }

    /// DER ECDSA signature over `message`, base64. `confirm` uses the Touch ID
    /// key and shows the system prompt with `reason`.
    static func sign(_ message: String, confirm: Bool, reason: String = "") throws -> String {
        let account = confirm ? confirmAccount : deviceAccount
        guard let blob = Keychain.get(account) else { throw AppError.message("This \(Platform.noun)'s app keys are missing. Pair again.") }
        let data = Data(message.utf8)
        switch kind ?? .secureEnclave {
        case .secureEnclave:
            let ctx = LAContext()
            if confirm {
                ctx.localizedReason = reason.isEmpty ? "confirm it’s you to your home server" : reason
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: ctx)
            return try key.signature(for: data).derRepresentation.base64EncodedString()
        case .software:
            if confirm { try LocalAuth.require(reason: reason) }
            let key = try P256.Signing.PrivateKey(rawRepresentation: blob)
            return try key.signature(for: data).derRepresentation.base64EncodedString()
        }
    }
}

enum LocalAuth {
    /// Touch ID or the Mac's password, for the software-key fallback.
    static func require(reason: String) throws {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            throw AppError.message("This \(Platform.noun) can't confirm it's you (no password or \(Platform.biometry) set).")
        }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var failure: Error?
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason.isEmpty ? "confirm it’s you" : reason) { success, e in
            ok = success
            failure = e
            sem.signal()
        }
        sem.wait()
        if !ok { throw failure ?? AppError.message("Not confirmed.") }
    }
}
