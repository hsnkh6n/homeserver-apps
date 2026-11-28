#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Network
import Observation

/// Keeps the app connected by itself.
///
///   * Network changes (Wi-Fi ⇄ Ethernet, leaving the house, Tailscale
///     turning on or off — its tunnel is a network interface) → look again
///     for the best address within a second.
///   * Lid closed → open: pooled connections are dead; they are dropped and
///     the best address is found again as soon as the network is back, then
///     every screen reloads.
///   * Every 30 s: is the address in use still answering? And if we're on
///     the public portal (or the cable), has Tailscale come back? Switch up.
///   * Offline: retry at 2, 4, 8, 15, 30 s… — and at once when the network
///     changes.
@MainActor
@Observable
final class ConnectionManager {
    enum State: Equatable {
        case connecting
        case online
        case offline(String)
    }

    var state: State = .connecting
    var nextRetry: Date?
    var lastChange = Date()
    /// Bumped whenever the app should reload what's on screen (reconnected
    /// after a drop, switched address, woke from sleep).
    var generation = 0

    @ObservationIgnored weak var api: APIClient?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var poked = false
    @ObservationIgnored private var backoff: Double = 2
    @ObservationIgnored private var lastPathSig = ""
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var tick = 0
    @ObservationIgnored private var working = false

    func start(api: APIClient) {
        guard loop == nil else { return }
        self.api = api
        api.onNetworkTrouble = { [weak self] in self?.trouble() }

        // Network changes, Tailscale's utun included.
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let sig = "\(path.status)|" + path.availableInterfaces.map { "\($0.name)" }.sorted().joined(separator: ",")
            Task { @MainActor in self?.pathChanged(sig, satisfied: path.status == .satisfied) }
        }
        m.start(queue: DispatchQueue(label: "homeserver.path"))
        monitor = m

        // Sleep and wake.
        #if os(macOS)
        let nc = NSWorkspace.shared.notificationCenter
        let wakes = [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification]
        #else
        // iPhone: "woke" = the app came back to the front (it is suspended
        // in the background, so every return is like waking from sleep).
        let nc = NotificationCenter.default
        let wakes = [UIApplication.willEnterForegroundNotification]
        #endif
        for name in wakes {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.woke() }
            })
        }

        loop = Task { @MainActor [weak self] in
            await self?.connect(reason: "start")
            while let self, !Task.isCancelled {
                let wait: Double
                switch self.state {
                case .online: wait = 30
                default: wait = self.backoff
                }
                self.nextRetry = Date().addingTimeInterval(wait)
                var waited = 0.0
                while waited < wait && !self.poked && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    waited += 0.25
                }
                self.poked = false
                self.nextRetry = nil
                await self.heartbeat()
            }
        }
    }

    func stop() {
        loop?.cancel(); loop = nil
        monitor?.cancel(); monitor = nil
        #if os(macOS)
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        #else
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        #endif
        observers = []
    }

    /// "Try now".
    func retryNow() {
        backoff = 2
        poked = true
        if case .online = state {} else { state = .connecting }
    }

    // ------------------------------------------------------------------ events

    private func pathChanged(_ sig: String, satisfied: Bool) {
        defer { lastPathSig = sig }
        guard !lastPathSig.isEmpty, sig != lastPathSig else { return }
        if !satisfied {
            state = .offline("No network.")
            return
        }
        // Give the new interface a moment (DHCP, Tailscale's handshake).
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            self.api?.resetSession()
            self.backoff = 2
            self.poked = true
            self.forceNext = true
        }
    }

    private func woke() {
        api?.resetSession()
        state = .connecting
        backoff = 2
        forceNext = true
        // The network usually needs a few seconds after the lid opens; the
        // path monitor pokes again when it's really up.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            self.poked = true
        }
    }

    private func trouble() {
        if case .online = state { state = .connecting }
        forceNext = true
        poked = true
    }

    @ObservationIgnored private var forceNext = false

    // ------------------------------------------------------------------ work

    private func heartbeat() async {
        guard let api, !working else { return }
        tick += 1
        if forceNext {
            forceNext = false
            await connect(reason: "change")
            return
        }
        switch state {
        case .online:
            if !(await api.stillThere()) {
                await connect(reason: "lost")
            } else if tick % 2 == 0, await api.betterRouteAvailable() {
                await connect(reason: "upgrade")                 // e.g. Tailscale is back
            }
        default:
            await connect(reason: "retry")
        }
    }

    private func connect(reason: String) async {
        guard let api, !working else { return }
        working = true
        defer { working = false }
        let before = api.route
        let wasOnline = state == .online
        do {
            _ = try await api.resolve(force: true)
            state = .online
            backoff = 2
            if !wasOnline || api.route != before || reason == "change" {
                lastChange = Date()
                generation += 1                                  // screens reload
            }
        } catch {
            state = .offline(error.localizedDescription)
            backoff = min(backoff * 2, 30)
        }
    }
}
