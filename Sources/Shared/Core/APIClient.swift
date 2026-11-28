import Foundation

enum AppError: LocalizedError {
    case message(String)
    case api(status: Int, code: String, message: String, body: JSON)
    case unreachable(String)
    case signedOut(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        case .api(_, _, let m, _): return m
        case .unreachable(let m): return m
        case .signedOut(let m): return m
        }
    }

    var code: String {
        if case .api(_, let c, _, _) = self { return c }
        return ""
    }
}

/// A file part for multipart uploads (chunks, .torrent files, backups).
struct FilePart {
    var field: String
    var filename: String
    var data: Data
    var mime = "application/octet-stream"
}

/// Talks to /api/v1. Holds the access token in memory only; the long-lived
/// credential is the Secure Enclave key, used to get a new token whenever
/// this one is close to expiring (or the server says it has).
@MainActor
final class APIClient {
    var profile: ServerProfile
    private(set) var base: URL?
    private(set) var route: Route?
    private var resolvedAt = Date.distantPast
    private var token: String?
    private var tokenExpires = Date.distantPast
    private var refreshing: Task<Void, Error>?

    var deviceID: String? {
        get { UserDefaults.standard.string(forKey: "device-id") }
        set { UserDefaults.standard.set(newValue, forKey: "device-id") }
    }

    /// Called when the server says this app is no longer paired.
    var onSignedOut: ((String) -> Void)?
    /// Called when a user account outside the house needs the admin's
    /// password for a delete (public_access.ADMIN_APPROVAL_ENDPOINTS).
    var askAdminApproval: (() async -> (password: String, totp: String)?)?
    /// Route changes, for the status line.
    var onRoute: ((Route?) -> Void)?
    /// A request failed because the network did (ConnectionManager reacts).
    var onNetworkTrouble: (() -> Void)?

    private(set) var session: URLSession
    private(set) var latencyMs: Int?
    /// Routes the server refused for this account ("home_only": the admin
    /// over the public portal), skipped until the date.
    private var refused: [Route: Date] = [:]
    static let retryable: [URLError.Code] = [.cannotConnectToHost, .timedOut, .networkConnectionLost, .cannotFindHost,
                                             .notConnectedToInternet, .secureConnectionFailed, .dnsLookupFailed,
                                             .cannotLoadFromNetwork, .internationalRoamingOff, .dataNotAllowed,
                                             .callIsActive, .resourceUnavailable, .badServerResponse]

    init(profile: ServerProfile) {
        self.profile = profile
        session = Self.makeSession()
    }

    private static func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral          // no cookies, no cache on disk
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Short enough that a dead connection (after sleep, or Tailscale
        // dropping) is noticed in seconds, not half a minute. Big transfers
        // are fine: this is the idle time between packets, not the total.
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        cfg.tlsMinimumSupportedProtocolVersion = .TLSv12
        cfg.httpAdditionalHeaders = ["User-Agent": "HomeServerMac/1.1 (macOS)", "X-Hsnk-App": "mac"]
        return URLSession(configuration: cfg, delegate: TrustStore.shared, delegateQueue: nil)
    }

    /// After sleep or a network change the pooled connections are dead but
    /// don't know it yet: drop them all and start clean.
    func resetSession() {
        // Many requests can fail together (every screen polls); one reset
        // is enough — a second would cancel the requests the first started.
        guard Date().timeIntervalSince(lastReset) > 3 else { return }
        lastReset = Date()
        session.invalidateAndCancel()
        session = Self.makeSession()
        forgetRoute()
    }
    private var lastReset = Date.distantPast
    private var lastFailure: (at: Date, error: Error)?

    var isPaired: Bool { deviceID != nil && DeviceKeys.exist }

    // ------------------------------------------------------------------ routes

    /// Ask every candidate address at once and take the best one that
    /// answers: the backup cable, then Tailscale, then the public portal
    /// (the order in ServerProfile.candidates). A slower, preferred address
    /// still wins if it answers within a moment of the first. Cached for a
    /// minute; ConnectionManager forces a fresh look after sleep, network
    /// changes and errors.
    func resolve(force: Bool = false) async throws -> URL {
        if !force, let b = base, Date().timeIntervalSince(resolvedAt) < 60 { return b }
        if let t = resolving { return try await t.value }       // one look at a time; join it
        // Just failed: don't probe again for every poll; ConnectionManager
        // keeps looking and a forced look always goes through.
        if !force, let f = lastFailure, Date().timeIntervalSince(f.at) < 4 { throw f.error }
        let t = Task { @MainActor in
            defer { self.resolving = nil }
            return try await self.doResolve()
        }
        resolving = t
        return try await t.value
    }

    private var resolving: Task<URL, Error>?

    private func doResolve() async throws -> URL {
        let now = Date()
        refused = refused.filter { $0.value > now }
        let all = profile.candidates
        let cands = all.filter { refused[$0.0] == nil }
        guard !all.isEmpty else { throw AppError.message("Set the server's address in Settings (https:// only).") }
        guard !cands.isEmpty else {
            let e = refusedError()
            lastFailure = (Date(), e)
            throw e
        }

        var found: [(rank: Int, route: Route, url: URL, ms: Int)] = []
        var tried: [String] = []
        await withTaskGroup(of: (Int, Route, URL, Int?, String).self) { group in
            for (rank, (r, url)) in cands.enumerated() {
                group.addTask { [session] in
                    let (ms, why) = await Self.probe(url, session: session, timeout: 4)
                    return (rank, r, url, ms, why)
                }
            }
            var timerStarted = false
            for await (rank, r, url, ms, why) in group {
                if rank < 0 { group.cancelAll(); break }       // grace period over
                if let ms {
                    found.append((rank, r, url, ms))
                    // The best possible answer is in: stop waiting for the rest.
                    if rank == 0 { group.cancelAll(); break }
                    // Otherwise give better-ranked routes 1.5 s more.
                    if !timerStarted {
                        timerStarted = true
                        group.addTask {
                            try? await Task.sleep(for: .milliseconds(1500))
                            return (-1, r, url, nil, "")
                        }
                    }
                } else {
                    tried.append("\(r.rawValue): \(why)")
                }
            }
        }
        guard let best = found.min(by: { $0.rank < $1.rank }) else {
            base = nil; route = nil; latencyMs = nil
            onRoute?(nil)
            let e = AppError.unreachable("Can't reach the server right now. " + tried.joined(separator: " · "))
            lastFailure = (Date(), e)
            throw e
        }
        lastFailure = nil
        if tokenBase != best.url { token = nil; tokenExpires = .distantPast }    // tokens are per address
        base = best.url; route = best.route; latencyMs = best.ms; resolvedAt = Date()
        onRoute?(best.route)
        return best.url
    }

    /// Latency in ms of GET /api/v1/ at `url`, or nil and why not.
    nonisolated static func probe(_ url: URL, session: URLSession, timeout: TimeInterval) async -> (Int?, String) {
        var req = URLRequest(url: url.appending(path: "api/v1/"))
        req.timeoutInterval = timeout
        let t0 = Date()
        do {
            let (data, resp) = try await session.data(for: req)
            guard let h = resp as? HTTPURLResponse else { return (nil, "no answer") }
            guard h.statusCode == 200, (try? JSON(data: data))?["api"].text == "home-server" else {
                return (nil, "HTTP \(h.statusCode)")
            }
            return (Int(Date().timeIntervalSince(t0) * 1000), "")
        } catch let e as URLError {
            switch e.code {
            case .cannotFindHost, .dnsLookupFailed: return (nil, "name not found")
            case .timedOut: return (nil, "no answer")
            case .notConnectedToInternet: return (nil, "offline")
            case .cancelled: return (nil, "skipped")
            case .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .secureConnectionFailed:
                return (nil, "certificate not trusted")
            default: return (nil, e.localizedDescription)
            }
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    /// Is the address in use still answering? (ConnectionManager's heartbeat.)
    func stillThere() async -> Bool {
        guard let b = base else { return false }
        let (ms, _) = await Self.probe(b, session: session, timeout: 5)
        if let ms { latencyMs = ms }
        return ms != nil
    }

    /// Would a better-ranked address answer now? (e.g. Tailscale came back
    /// while we're on the public portal.)
    func betterRouteAvailable() async -> Bool {
        guard let current = route else { return false }
        let now = Date()
        let cands = profile.candidates.filter { refused[$0.0] == nil || refused[$0.0]! < now }
        guard let mine = cands.firstIndex(where: { $0.0 == current }), mine > 0 else { return false }
        for (_, url) in cands[..<mine] {
            let (ms, _) = await Self.probe(url, session: session, timeout: 3)
            if ms != nil { return true }
        }
        return false
    }

    private func refusedError() -> AppError {
        .unreachable("Your admin account works over Tailscale or at home, not the public portal — "
                     + "and Tailscale isn't connected. Turn Tailscale on; the app reconnects by itself.")
    }

    /// Look again before the next request. (The address is kept so a token
    /// survives when the same address wins again.)
    func forgetRoute() { resolvedAt = .distantPast }

    // ------------------------------------------------------------------ pairing

    func enroll(username: String, password: String, totp: String, deviceName: String) async throws -> JSON {
        let keys = try DeviceKeys.create()
        let body: [String: Any] = [
            "username": username, "password": password, "totp": totp,
            "device": ["name": deviceName, "platform": Platform.name, "key": keys.device, "confirm_key": keys.confirm],
        ]
        do {
            let j = try await raw("POST", "/auth/app/enroll", json: body)
            deviceID = j["device_id"].text
            adopt(token: j["access_token"].text, expiresIn: j["expires_in"].double ?? 900)
            return j
        } catch {
            DeviceKeys.forget()
            throw error
        }
    }

    /// v3.9: pair through the browser sheet (passkey). See WebSignIn.
    func enrollWithPasskey(deviceName: String, signIn: WebSignIn) async throws -> JSON {
        let b = try await resolve(force: true)
        let pkce = WebSignIn.PKCE()
        let ticket = try await signIn.run(base: b, pkce: pkce, deviceName: deviceName)
        let keys = try DeviceKeys.create()
        let body: [String: Any] = [
            "ticket": ticket, "verifier": pkce.verifier,
            "device": ["name": deviceName, "platform": Platform.name, "key": keys.device, "confirm_key": keys.confirm],
        ]
        do {
            let j = try await raw("POST", "/auth/app/enroll", json: body)
            deviceID = j["device_id"].text
            adopt(token: j["access_token"].text, expiresIn: j["expires_in"].double ?? 900)
            return j
        } catch {
            DeviceKeys.forget()
            throw error
        }
    }

    func unpair(tellServer: Bool) async {
        if tellServer, token != nil { _ = try? await request("POST", "/auth/app/signout") }
        DeviceKeys.forget()
        deviceID = nil
        token = nil
        tokenExpires = .distantPast
    }

    // ------------------------------------------------------------------ tokens

    private var tokenBase: URL?

    private func adopt(token t: String, expiresIn: Double) {
        guard t.hasPrefix("hsa1.") else { return }
        token = t
        tokenBase = base
        tokenExpires = Date().addingTimeInterval(expiresIn - 60)
    }

    private func ensureToken() async throws {
        if token != nil && Date() < tokenExpires { return }
        try await refreshToken()
    }

    func refreshToken(touchID: Bool = false) async throws {
        if let t = refreshing { return try await t.value }
        let t = Task { @MainActor in
            defer { self.refreshing = nil }
            try await self.doRefresh(touchID: touchID)
        }
        refreshing = t
        try await t.value
    }

    private func doRefresh(touchID: Bool) async throws {
        guard let dev = deviceID, DeviceKeys.exist else { throw AppError.signedOut("This \(Platform.noun) isn't paired.") }
        let ch = try await raw("POST", "/auth/app/challenge", json: ["purpose": "token"])
        let challenge = ch["challenge"].text, host = ch["host"].text
        let msg = "hsnk-app-v1\ntoken\n\(dev)\n\(challenge)\n\(host)"
        let sig = try await Task.detached(priority: .userInitiated) {
            try DeviceKeys.sign(msg, confirm: touchID, reason: "sign in to your home server from outside")
        }.value
        do {
            let j = try await raw("POST", "/auth/app/token",
                                  json: ["device_id": dev, "challenge": challenge, "signature": sig, "touch_id": touchID])
            adopt(token: j["access_token"].text, expiresIn: j["expires_in"].double ?? 900)
        } catch AppError.api(_, let code, let m, _) {
            switch code {
            case "touch_id_required" where !touchID: try await doRefresh(touchID: true)
            case "home_only":
                // This account can't use this address (the admin over the
                // public portal): skip it for 10 minutes and use another.
                if let r = route { refused[r] = Date().addingTimeInterval(600) }
                forgetRoute()
                _ = try await resolve(force: true)            // throws the friendly "turn Tailscale on" if none
                try await doRefresh(touchID: touchID)
            case "device_revoked":
                await unpair(tellServer: false)
                onSignedOut?(m)
                throw AppError.signedOut(m)
            default: throw AppError.api(status: 401, code: code, message: m, body: .null)
            }
        }
    }

    /// "Confirm it's you" with Touch ID — the confirm key signs a challenge.
    func confirmWithTouchID(reason: String = "confirm a sensitive change on your home server") async throws {
        guard let dev = deviceID else { throw AppError.signedOut("This \(Platform.noun) isn't paired.") }
        let ch = try await raw("POST", "/auth/app/challenge", json: ["purpose": "confirm"])
        let challenge = ch["challenge"].text, host = ch["host"].text
        let msg = "hsnk-app-v1\nconfirm\n\(dev)\n\(challenge)\n\(host)"
        let sig = try await Task.detached(priority: .userInitiated) {
            try DeviceKeys.sign(msg, confirm: true, reason: reason)
        }.value
        let j = try await request("POST", "/auth/app/confirm", json: ["challenge": challenge, "signature": sig],
                                  handleReauth: false)
        adopt(token: j["access_token"].text, expiresIn: max(60, tokenExpires.timeIntervalSinceNow + 60))
    }

    // ------------------------------------------------------------------ requests

    /// An authenticated call. Handles token refresh, Touch ID confirmation,
    /// the admin-approval prompt (users outside), and a changed route.
    @discardableResult
    func request(_ method: String, _ path: String, query: [String: String] = [:], queryItems: [URLQueryItem] = [],
                 json: [String: Any]? = nil, form: [String: String]? = nil, files: [FilePart] = [],
                 handleReauth: Bool = true, askApproval: Bool = true, attempt: Int = 0) async throws -> JSON {
        try await ensureToken()
        let (data, http) = try await send(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                          files: files, auth: true)
        let body = (try? JSON(data: data)) ?? .null
        if http.statusCode == 401 && attempt < 2 {
            let code = body["error"].text
            if code == "token_expired" || code == "token_invalid" {
                token = nil
                try await refreshToken()
                return try await request(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                         files: files, handleReauth: handleReauth, askApproval: askApproval, attempt: attempt + 1)
            }
            if body["reauth_required"].isTrue && handleReauth {
                try await confirmWithTouchID()
                return try await request(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                         files: files, handleReauth: false, askApproval: askApproval, attempt: attempt + 1)
            }
            if body["admin_approval_required"].isTrue, askApproval, let ask = askAdminApproval {
                guard let cred = await ask() else { throw AppError.message("Cancelled.") }
                _ = try await request("POST", "/auth/admin-approve", json: ["password": cred.password, "totp": cred.totp])
                return try await request(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                         files: files, handleReauth: handleReauth, askApproval: askApproval, attempt: attempt + 1)
            }
            if code == "device_revoked" || code == "not_signed_in" {
                await unpair(tellServer: false)
                let m = body["message"].string ?? "Signed out."
                onSignedOut?(m)
                throw AppError.signedOut(m)
            }
        }
        if http.statusCode == 403 && body["error"].text == "home_only" {
            throw AppError.api(status: 403, code: "home_only", message: body["message"].text, body: body)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AppError.api(status: http.statusCode, code: body["error"].string ?? "http_\(http.statusCode)",
                               message: body["message"].string ?? body["error"].string ?? "The server answered \(http.statusCode).",
                               body: body)
        }
        if case .null = body, !data.isEmpty, let s = String(data: data, encoding: .utf8) { return .string(s) }
        return body
    }

    /// A call that must succeed with "ok": true.
    @discardableResult
    func action(_ method: String = "POST", _ path: String, json: [String: Any]? = nil, form: [String: String]? = nil,
                files: [FilePart] = []) async throws -> JSON {
        let j = try await request(method, path, json: json, form: form, files: files)
        if j["ok"].bool == false || !j["error"].isNull && j["ok"].isNull {
            throw AppError.message(j["message"].string ?? j["error"].string ?? "That didn't work.")
        }
        return j
    }

    /// Raw bytes (thumbnails, previews, CSV).
    func data(_ path: String, query: [String: String] = [:], queryItems: [URLQueryItem] = [],
              headers: [String: String] = [:]) async throws -> Data {
        try await ensureToken()
        var (d, http) = try await send("GET", path, query: query, queryItems: queryItems, headers: headers, auth: true)
        if http.statusCode == 401 {
            token = nil
            try await refreshToken()
            (d, http) = try await send("GET", path, query: query, queryItems: queryItems, headers: headers, auth: true)
        }
        guard (200..<300).contains(http.statusCode) else {
            let j = (try? JSON(data: d)) ?? .null
            throw AppError.message(j["message"].string ?? "The server answered \(http.statusCode).")
        }
        return d
    }

    /// Download to a file on disk (streams; doesn't hold it in memory).
    func download(_ path: String, query: [String: String] = [:], queryItems: [URLQueryItem] = [], to dest: URL) async throws {
        try await ensureToken()
        var req = try await build("GET", path, query: query, queryItems: queryItems, auth: true)
        var result: (URL, URLResponse)
        do {
            result = try await session.download(for: req)
        } catch let e as URLError where Self.retryable.contains(e.code) {
            onNetworkTrouble?()
            resetSession()
            _ = try await resolve(force: true)
            try await ensureToken()
            req = try await build("GET", path, query: query, queryItems: queryItems, auth: true)
            result = try await session.download(for: req)
        }
        let (tmp, resp) = result
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AppError.message("Download failed (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    /// For AVPlayer: the URL plus the header it must send.
    func streamRequest(_ path: String, query: [String: String]) async throws -> (URL, [String: String]) {
        try await ensureToken()
        let req = try await build("GET", path, query: query, auth: true)
        return (req.url!, ["Authorization": req.value(forHTTPHeaderField: "Authorization") ?? ""])
    }

    // ------------------------------------------------------------------ plumbing

    private func raw(_ method: String, _ path: String, json: [String: Any]) async throws -> JSON {
        let (data, http) = try await send(method, path, json: json, auth: false)
        let body = (try? JSON(data: data)) ?? .null
        guard (200..<300).contains(http.statusCode) else {
            throw AppError.api(status: http.statusCode, code: body["error"].string ?? "http_\(http.statusCode)",
                               message: body["message"].string ?? "The server answered \(http.statusCode).", body: body)
        }
        return body
    }

    private func build(_ method: String, _ path: String, query: [String: String] = [:], queryItems: [URLQueryItem] = [],
                       json: [String: Any]? = nil, form: [String: String]? = nil, files: [FilePart] = [],
                       headers: [String: String] = [:], auth: Bool) async throws -> URLRequest {
        let b = try await resolve()
        var comps = URLComponents(url: b.appending(path: "api/v1" + path), resolvingAgainstBaseURL: false)!
        var items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } + queryItems
        if items.isEmpty { items = [] }
        comps.queryItems = items.isEmpty ? nil : items
        // "+" in a query value must be sent as %2B, not read as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("adblock", forHTTPHeaderField: "X-Requested-With")   // AdGuard's same-site guard; JSON errors
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if auth, let t = token { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        if !files.isEmpty || form != nil {
            let boundary = "hsnk-\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var body = Data()
            func add(_ s: String) { body.append(Data(s.utf8)) }
            for (k, v) in form ?? [:] {
                add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n")
            }
            for f in files {
                let name = f.filename.replacingOccurrences(of: "\"", with: "_")
                add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(f.field)\"; filename=\"\(name)\"\r\n")
                add("Content-Type: \(f.mime)\r\n\r\n")
                body.append(f.data)
                add("\r\n")
            }
            add("--\(boundary)--\r\n")
            req.httpBody = body
        } else if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        return req
    }

    private func send(_ method: String, _ path: String, query: [String: String] = [:], queryItems: [URLQueryItem] = [],
                      json: [String: Any]? = nil, form: [String: String]? = nil, files: [FilePart] = [],
                      headers: [String: String] = [:], auth: Bool, retried: Bool = false) async throws -> (Data, HTTPURLResponse) {
        let req = try await build(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                  files: files, headers: headers, auth: auth)
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw AppError.message("No answer from the server.") }
            if let t = http.value(forHTTPHeaderField: "X-App-Token"), auth {
                adopt(token: t, expiresIn: max(60, tokenExpires.timeIntervalSinceNow + 60))
            }
            return (data, http)
        } catch let e as URLError where Self.retryable.contains(e.code) {
            onNetworkTrouble?()
            guard !retried else {
                throw AppError.unreachable("Lost the connection to the server — reconnecting…")
            }
            // Left the house / Tailscale went down / woke from sleep: drop
            // the dead connections, find the best address again, retry once.
            resetSession()
            _ = try await resolve(force: true)
            if auth { try await ensureToken() }
            return try await send(method, path, query: query, queryItems: queryItems, json: json, form: form,
                                  files: files, headers: headers, auth: auth, retried: true)
        }
    }
}
