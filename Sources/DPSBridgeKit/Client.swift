// SPDX-License-Identifier: GPL-3.0-or-later
// Bridge API v1 client: keeps a WebSocket to the bridge, reconnects with a growing
// pause and mirrors the bridge state as observable properties. Main thread only.
import Foundation
import Observation

@MainActor @Observable public final class BridgeClient {
    public enum Link: Equatable { case offline, connecting, online }

    public private(set) var link = Link.offline
    public private(set) var role = "view"
    public private(set) var bridgeName = ""
    /// The bridge asks for Wi-Fi settings (see `Welcome.setup`); `setupHost` — where it will be afterwards.
    public private(set) var setup = false
    public private(set) var setupHost: String?
    public private(set) var state = BridgeState()
    public private(set) var tm: Telemetry?
    public private(set) var history: [Telemetry] = []
    public private(set) var program = ProgramStatus()
    /// Protections, link loss, end of charge — for alarms and banners.
    @ObservationIgnored public var onEvent: (BridgeEvent) -> Void = { _ in }

    public static let historyCap = 14_400   // 2 h at 2 Hz
    /// The bridge pings every 2 s; silence for this long means the link is dead.
    static let silenceLimit = 6.0

    @ObservationIgnored private let clientName: String
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var pending: [Int: CheckedContinuation<Ack, Never>] = [:]
    @ObservationIgnored private var lastRx = Date()

    public init(clientName: String) { self.clientName = clientName }

    /// Connects and keeps reconnecting until `disconnect()`.
    public func connect(_ address: BridgeAddress) {
        disconnect()
        guard let url = address.wsURL else { return }
        loop = Task { [weak self] in await self?.run(url, address.token) }
    }

    public func disconnect() {
        loop?.cancel()
        loop = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        offline()
    }

    private func offline() {
        link = .offline
        pending.values.forEach { $0.resume(returning: Ack(id: 0, ok: false, err: "offline")) }
        pending = [:]
    }

    private func run(_ url: URL, _ token: String?) async {
        var pause = 0.5
        while !Task.isCancelled {
            link = .connecting
            let ws = URLSession.shared.webSocketTask(with: url)
            socket = ws
            ws.resume()
            lastRx = Date()
            let watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self else { return }
                    if Date().timeIntervalSince(lastRx) > Self.silenceLimit { ws.cancel(with: .goingAway, reason: nil) }
                }
            }
            do {
                try await ws.send(.string(Self.encode(.hello(client: clientName, token: token))))
                while true {
                    let frame = try await ws.receive()
                    guard socket === ws else { break }   // disconnect() or a new connect() meanwhile
                    lastRx = Date()
                    pause = 0.5
                    if case .string(let text) = frame, let m = try? JSONDecoder().decode(ServerMsg.self, from: Data(text.utf8)) {
                        apply(m)
                    }
                }
            } catch {}
            watchdog.cancel()
            ws.cancel(with: .goingAway, reason: nil)
            guard socket === ws else { return }
            socket = nil
            offline()
            try? await Task.sleep(for: .seconds(pause))
            pause = min(pause * 2, 8)
        }
    }

    private func apply(_ m: ServerMsg) {
        switch m {
        case .welcome(let w):
            role = w.role
            bridgeName = w.name
            setup = w.setup ?? false
            setupHost = w.host
            link = .online
        case .state(let s):
            state = s
            if !s.connected { tm = nil }
        case .tm(let t):
            tm = t
            history.append(t)
            if history.count > Self.historyCap + 1000 { history.removeFirst(1000) }
        case .history(let h):
            // after a reconnect: keep what we had before the gap, the bridge fills in the rest
            let from = h.tm.first?.ts ?? .infinity
            history = history.filter { $0.ts < from } + h.tm
            if state.connected { tm = h.tm.last ?? tm }
        case .event(let e):
            onEvent(e)
        case .program(let p):
            program = p
        case .ack(let a):
            pending.removeValue(forKey: a.id)?.resume(returning: a)
        case .ping:
            break
        }
    }

    private static func encode(_ m: ClientMsg) -> String {
        String(decoding: (try? JSONEncoder().encode(m)) ?? Data(), as: UTF8.self)
    }

    // ---- commands ------------------------------------------------------------

    /// Always returns: a refusal, a lost link or an unsent command come back as ok == false.
    @discardableResult
    public func send(_ cmd: ClientMsg) async -> Ack {
        guard link == .online, let ws = socket else { return Ack(id: 0, ok: false, err: "offline") }
        var m = cmd
        let id = nextID
        nextID += 1
        m.id = id
        return await withCheckedContinuation { cont in
            pending[id] = cont
            ws.send(.string(Self.encode(m))) { [weak self] err in
                guard err != nil else { return }
                Task { @MainActor in self?.pending.removeValue(forKey: id)?.resume(returning: Ack(id: id, ok: false, err: "offline")) }
            }
        }
    }

    @discardableResult public func set(v: Double? = nil, i: Double? = nil) async -> Ack {
        await send(.cmd("set") { $0.v = v; $0.i = i })
    }

    @discardableResult public func output(_ on: Bool, confirm: Bool = false) async -> Ack {
        await send(.cmd("output") { $0.on = on; $0.confirm = confirm ? true : nil })
    }

    @discardableResult public func estop() async -> Ack { await send(.cmd("estop")) }

    @discardableResult public func applyPreset(_ n: Int) async -> Ack { await send(.cmd("preset.apply") { $0.n = n }) }

    @discardableResult public func savePreset(_ n: Int, v: Double, i: Double) async -> Ack {
        await send(.cmd("preset.save") { $0.n = n; $0.v = v; $0.i = i })
    }

    @discardableResult public func metering(_ on: Bool) async -> Ack { await send(.cmd("metering") { $0.on = on }) }

    /// nil — no limit.
    @discardableResult public func limits(vmax: Double?, imax: Double?) async -> Ack {
        await send(.cmd("limits") { $0.vmax = vmax ?? 0; $0.imax = imax ?? 0 })
    }

    @discardableResult public func startCharge(_ p: Program) async -> Ack {
        await send(.cmd("program.start") { $0.program = p })
    }

    @discardableResult public func stopProgram() async -> Ack { await send(.cmd("program.stop")) }

    /// Standalone bridges only: saves the network and restarts the bridge into it.
    @discardableResult public func wifi(ssid: String, pass: String) async -> Ack {
        await send(.cmd("wifi") { $0.ssid = ssid; $0.pass = pass })
    }
}
