import CryptoKit
import Foundation
import Security

enum ConnectionMode: String, CaseIterable, Identifiable, Codable {
    case automatic, tailscale, publicPortal, cable
    var id: String { rawValue }
    var label: String {
        switch self {
        case .automatic: return "Automatic (Tailscale first, then the public portal)"
        case .tailscale: return "Tailscale only"
        case .publicPortal: return "Public web portal only"
        case .cable: return "Backup cable / LAN address only"
        }
    }
    var short: String {
        switch self {
        case .automatic: return "Automatic"
        case .tailscale: return "Tailscale"
        case .publicPortal: return "Public portal"
        case .cable: return "Backup cable"
        }
    }
}

enum Route: String { case tailscale = "Tailscale", publicPortal = "Public portal", cable = "Backup cable" }

/// Where the server is. Not secret: kept in UserDefaults.
struct ServerProfile: Codable, Equatable {
    var tailscaleURL = "https://bubly.your-tailnet.ts.net"
    var publicURL = "https://hsnk-server.com"
    var cableURL = "https://10.77.77.1"
    var mode: ConnectionMode = .automatic

    static let key = "server-profile"

    static func load() -> ServerProfile {
        guard let d = UserDefaults.standard.data(forKey: key),
              let p = try? JSONDecoder().decode(ServerProfile.self, from: d) else { return ServerProfile() }
        return p
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    /// Candidates in the order they're tried.
    var candidates: [(Route, URL)] {
        func u(_ s: String) -> URL? {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: t), url.scheme == "https", url.host != nil else { return nil }
            return url
        }
        var out: [(Route, URL)] = []
        switch mode {
        case .automatic:
            if let x = u(tailscaleURL) { out.append((.tailscale, x)) }
            if let x = u(cableURL) { out.append((.cable, x)) }
            if let x = u(publicURL) { out.append((.publicPortal, x)) }
        case .tailscale: if let x = u(tailscaleURL) { out.append((.tailscale, x)) }
        case .publicPortal: if let x = u(publicURL) { out.append((.publicPortal, x)) }
        case .cable: if let x = u(cableURL) { out.append((.cable, x)) }
        }
        return out
    }
}

/// Certificate checks. A real certificate (Tailscale's `make cert`, the
/// Cloudflare edge) is trusted the normal way. The backup-cable address has
/// the server's self-signed one: it is accepted only when its SHA-256 matches
/// the one you approved in Settings (trust on first use, then pinned).
final class TrustStore: NSObject, URLSessionDelegate {
    static let shared = TrustStore()
    private let key = "pinned-certs"
    private let lock = NSLock()
    /// The last certificate a host offered that we didn't trust (for the UI).
    private(set) var lastRefused: [String: String] = [:]

    var pins: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    func pin(host: String, sha256: String) { var p = pins; p[host.lowercased()] = sha256; pins = p }
    func unpin(host: String) { var p = pins; p.removeValue(forKey: host.lowercased()); pins = p }

    func refused(host: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return lastRefused[host.lowercased()]
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let host = challenge.protectionSpace.host.lowercased()
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fp = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        if let pinned = pins[host], pinned == fp {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            lock.lock(); lastRefused[host] = fp; lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
