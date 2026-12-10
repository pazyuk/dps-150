// SPDX-License-Identifier: GPL-3.0-or-later
// Bridge mode: serves Bridge API v1 (docs/BRIDGE_API.md) over a WebSocket on the LAN,
// on top of Engine. API only, no UI: the iPad app, another Mac or a script are clients.
// Everything runs on one private queue; engine events arrive on it too.
import DPSBridgeKit
import Foundation
import Network

public final class BridgeServer {
    public struct Status: Equatable {
        public var running = false
        public var port: UInt16?
        public var clients = 0
        public var error: String?
        /// The pairing secret is the connected (or last connected) unit's own, not this
        /// bridge's: a client paired through another bridge of the same unit is paired here.
        public var deviceBound = false
        public init(running: Bool = false, port: UInt16? = nil, clients: Int = 0, error: String? = nil) {
            self.running = running; self.port = port; self.clients = clients; self.error = error
        }
    }

    /// Switching the output on above this setpoint needs "confirm": true.
    public static let confirmAbove = 5.5
    static let historyCap = 14_400        // 2 h at 2 Hz
    static let historyOnHello = 600.0     // seconds

    /// Called on the main queue.
    public var onStatus: (Status) -> Void = { _ in }
    /// Pairing secret: a client that knows it gets the "control" role, the rest only watch.
    ///
    /// It belongs to the power supply, not to the bridge: it is made from the unit's USB
    /// serial number (`Pairing.token`), so every bridge the unit is plugged into hands out
    /// the same one, and a client is paired once per unit. It is kept after the unit is
    /// unplugged, so that the code on the screen and the clients already paired stay valid.
    /// Until a unit with a serial number has been seen, and for the emulator, it is a random
    /// secret of this bridge's own, as it was for every bridge before 1.0.3.
    public var token: String { tokenLock.withLock { _token } }
    private let tokenLock = NSLock()   // read on the main queue for the QR code, written on `q`
    private var _token: String
    private let defaults: UserDefaults

    private final class Peer {
        let c: NWConnection
        var role: String?   // nil until hello
        init(_ c: NWConnection) { self.c = c }
    }

    private let engine: Engine
    private let q = DispatchQueue(label: "dps150.bridge")
    private let enc = JSONEncoder()
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var name = ""
    private var status = Status() { didSet { let s = status; DispatchQueue.main.async { [weak self] in self?.onStatus(s) } } }

    private var connected = false
    private var dev = DeviceState()
    private var sent = BridgeState()
    private var program = ProgramStatus()
    // ponytail: an array trimmed in chunks, history only since the app started and only in
    // memory. A ring buffer / a file when 2 h is not enough.
    private var history: [Telemetry] = []

    public init(engine: Engine, defaults: UserDefaults = .standard) {
        self.engine = engine
        self.defaults = defaults
        let own: String
        if let t = defaults.string(forKey: "bridgeToken") {
            own = t
        } else {
            // SystemRandomNumberGenerator is cryptographically secure on Apple platforms
            own = (0..<2).map { _ in String(UInt64.random(in: .min ... .max), radix: 16) }.joined()
            defaults.set(own, forKey: "bridgeToken")
        }
        let remembered = defaults.string(forKey: "bridgeDeviceToken")
        _token = remembered ?? own
        status.deviceBound = remembered != nil
        if let serial = engine.deviceSerial { adopt(serial: serial) }
        connected = engine.isConnected
        dev = engine.snapshot
        sent = makeState()
        engine.subscribe(on: q) { [weak self] in self?.onEvent($0) }
    }

    // ---- lifecycle -----------------------------------------------------------

    /// name — the Bonjour service name; nil — do not advertise (tests). port 0 — any free one.
    public func start(port: UInt16 = bridgeDefaultPort, name: String?) {
        q.sync {
            guard listener == nil else { return }
            self.name = name ?? "DPS-150"
            let ws = NWProtocolWebSocket.Options()
            ws.autoReplyPing = true
            let params = NWParameters.tcp
            params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
            do {
                let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port) ?? .any)
                if let name {
                    l.service = NWListener.Service(name: name, type: bridgeService,
                                                   txtRecord: NWTXTRecord(["v": String(bridgeAPIVersion)]))
                }
                l.newConnectionHandler = { [weak self] in self?.accept($0) }
                l.stateUpdateHandler = { [weak self, weak l] st in
                    guard let self, let l, listener === l else { return }
                    switch st {
                    case .ready: status = Status(running: true, port: l.port?.rawValue, clients: peers.count)
                    case .failed(let e):
                        stopLocked()
                        status.error = e.localizedDescription   // e.g. the port is taken
                    default: break
                    }
                }
                listener = l
                l.start(queue: q)
            } catch {
                status = Status(error: error.localizedDescription)
                return
            }
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now() + 2, repeating: 2)
            t.setEventHandler { [weak self] in self?.broadcast(.ping) }   // lets clients notice a dead link
            t.resume()
            timer = t
        }
    }

    public func stop() { q.sync { stopLocked() } }

    private func stopLocked() {
        listener?.cancel()
        listener = nil
        timer?.cancel()
        timer = nil
        peers.values.forEach { $0.c.cancel() }
        peers = [:]
        status = Status()
    }

    // ---- connections ---------------------------------------------------------

    private func accept(_ c: NWConnection) {
        let p = Peer(c)
        peers[ObjectIdentifier(p)] = p
        status.clients = peers.count
        c.stateUpdateHandler = { [weak self, weak p] st in
            guard let self, let p else { return }
            switch st {
            case .failed, .cancelled: drop(p)
            default: break
            }
        }
        c.start(queue: q)
        receive(p)
    }

    private func drop(_ p: Peer) {
        guard peers.removeValue(forKey: ObjectIdentifier(p)) != nil else { return }
        p.c.cancel()
        status.clients = peers.count
    }

    private func receive(_ p: Peer) {
        p.c.receiveMessage { [weak self, weak p] data, ctx, _, err in
            guard let self, let p, peers[ObjectIdentifier(p)] != nil else { return }
            let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if err != nil || meta?.opcode == .close { return drop(p) }
            // 64 KB is far above any valid message; garbage is ignored, as unknown "t" is
            if let data, data.count < 65_536, let m = try? JSONDecoder().decode(ClientMsg.self, from: data) {
                handle(m, p)
            }
            receive(p)
        }
    }

    // ponytail: no backpressure — a client that stops reading grows the send buffer until
    // its TCP connection dies. Drop slow peers when that shows up in practice.
    private func send(_ m: ServerMsg, to p: Peer) {
        guard let data = try? enc.encode(m) else { return }
        let ctx = NWConnection.ContentContext(identifier: "msg",
                                              metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        p.c.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func broadcast(_ m: ServerMsg) {
        for p in peers.values where p.role != nil { send(m, to: p) }
    }

    // ---- engine -> clients ---------------------------------------------------

    private func now() -> Double { (Date().timeIntervalSince1970 * 1000).rounded() }

    private func makeState() -> BridgeState {
        var s = BridgeState()
        s.connected = connected
        s.model = dev.model
        s.hw = dev.hwVersion
        s.fw = dev.fwVersion
        s.vset = dev.setVoltage
        s.iset = dev.setCurrent
        s.output = dev.outputOn
        s.protection = dev.protection
        s.presets = dev.presets.map { [$0.v, $0.i] }
        s.ovp = dev.ovp
        s.ocp = dev.ocp
        s.opp = dev.opp
        s.otp = dev.otp
        s.lvp = dev.lvp
        s.brightness = dev.brightness
        s.volume = dev.volume
        s.metering = dev.meteringOn
        s.vmaxDev = dev.maxVoltage
        s.imaxDev = dev.maxCurrent
        let l = engine.limits
        s.limitV = l.vmax
        s.limitI = l.imax
        return s
    }

    /// Takes the connected unit's secret for this bridge's. Clients that said hello before
    /// keep the role they were given; the code on the screen changes, hence the new status.
    private func adopt(serial: String) {
        let t = Pairing.token(serial: serial)
        defaults.set(t, forKey: "bridgeDeviceToken")
        tokenLock.withLock { _token = t }
        status.deviceBound = true   // assigned even when already true: the subscriber redraws the code
    }

    private func pushState() {
        let s = makeState()
        guard s != sent else { return }
        sent = s
        broadcast(.state(s))
    }

    private func event(_ level: String, _ code: String, _ msg: String) {
        broadcast(.event(BridgeEvent(ts: now(), level: level, code: code, msg: msg)))
    }

    private func onEvent(_ e: Engine.Event) {
        switch e {
        case .opened:
            connected = true
            if let serial = engine.deviceSerial { adopt(serial: serial) }
            pushState()
        case .closed:
            connected = false
            dev = DeviceState()
            pushState()
        case .frame(let s, let kind, _):
            let before = dev.protection ?? ""
            dev = s
            if kind == .measurement, let v = s.outVoltage, let i = s.outCurrent, let p = s.outPower {
                let tm = Telemetry(ts: now(), v: v, i: i, p: p, mode: s.mode, vin: s.inputVoltage,
                                   temp: s.temperature, ah: s.capacityAh, wh: s.energyWh)
                history.append(tm)
                if history.count > Self.historyCap + 1000 { history.removeFirst(1000) }
                broadcast(.tm(tm))
            }
            if let prot = s.protection, !prot.isEmpty, prot != before { event("alarm", "protection", prot) }
            pushState()
        case .silent:
            break
        case .lost(let msg, _):
            event("alarm", "link_lost", msg)
        case .limitsChanged:
            pushState()
        case .chargeStatus(let msg):
            program = ProgramStatus(state: "running", msg: msg)
            broadcast(.program(program))
        case .chargeFinished(let msg, let ok, let byUser):
            program = ProgramStatus(state: ok ? "done" : "aborted", msg: msg)
            broadcast(.program(program))
            if ok {
                event("info", "charge_done", msg)
            } else if byUser {
                event("warn", "charge_stopped", msg)
            } else {
                event("alarm", "charge_aborted", msg)
            }
        }
    }

    // ---- clients -> engine ---------------------------------------------------

    private struct Refusal: Error {
        let code: String
        var guards: [GuardInfo]?
    }

    private func handle(_ m: ClientMsg, _ p: Peer) {
        if m.t == "hello" {
            p.role = m.token == token ? "control" : "view"
            send(.welcome(Welcome(v: bridgeAPIVersion, name: name, role: p.role!)), to: p)
            send(.state(sent), to: p)
            let from = now() - Self.historyOnHello * 1000
            send(.history(History(tm: Array(history.drop { $0.ts < from }))), to: p)
            send(.program(program), to: p)
            return
        }
        guard m.t == "cmd", let id = m.id, let role = p.role else { return }
        do {
            guard role == "control" else { throw Refusal(code: "forbidden") }
            try exec(m)
            send(.ack(Ack(id: id, ok: true)), to: p)
        } catch let r as Refusal {
            send(.ack(Ack(id: id, ok: false, err: r.code, guards: r.guards)), to: p)
        } catch let e as EngineError {
            send(.ack(Ack(id: id, ok: false, err: e.code, msg: e.localizedDescription)), to: p)
        } catch {
            send(.ack(Ack(id: id, ok: false, err: "error", msg: error.localizedDescription)), to: p)
        }
    }

    private func exec(_ m: ClientMsg) throws {
        // The trust boundary: every number that came from the network is finite and not negative.
        let nums = [m.v, m.i, m.ovp, m.ocp, m.opp, m.otp, m.lvp, m.vmax, m.imax,
                    m.program?.v, m.program?.i, m.program?.cutoff, m.program?.maxMin, m.program?.maxMah]
        guard nums.allSatisfy({ $0.map { $0.isFinite && $0 >= 0 } ?? true }) else { throw Refusal(code: "bad_value") }

        switch m.op {
        case "set":
            try engine.set(v: m.v, i: m.i)
        case "output":
            guard let on = m.on else { throw Refusal(code: "bad_value") }
            if on, m.confirm != true, (dev.setVoltage ?? 0) > Self.confirmAbove { throw Refusal(code: "need_confirm") }
            try engine.setOutput(on)
        case "estop":
            engine.estop()
        case "preset.apply":
            guard let n = m.n, dev.presets.indices.contains(n - 1) else { throw Refusal(code: "bad_value") }
            try engine.set(v: dev.presets[n - 1].v, i: dev.presets[n - 1].i)
        case "preset.save":
            guard let n = m.n, (1...6).contains(n), let v = m.v ?? dev.setVoltage, let i = m.i ?? dev.setCurrent,
                  v <= 30, i <= 5.1 else { throw Refusal(code: "bad_value") }
            try engine.savePreset(n, v: v, i: i)
        case "protect":
            for (reg, value) in [(Reg.ovp, m.ovp), (Reg.ocp, m.ocp), (Reg.opp, m.opp), (Reg.otp, m.otp), (Reg.lvp, m.lvp)] {
                if let value { try engine.setProtection(reg, value) }
            }
        case "metering":
            guard let on = m.on else { throw Refusal(code: "bad_value") }
            try engine.setMetering(on)
        case "limits":   // 0 or absent — no limit
            engine.limits = Limits(vmax: m.vmax.flatMap { $0 > 0 ? $0 : nil }, imax: m.imax.flatMap { $0 > 0 ? $0 : nil })
        case "device":
            if let b = m.brightness { try engine.setBrightness(b) }
            if let v = m.volume { try engine.setVolume(v) }
        case "program.start":
            guard let p = m.program, p.type == "charge", p.v > 0, p.i > 0, (1...2880).contains(p.maxMin) else {
                throw Refusal(code: "bad_value")
            }
            if p.guards == nil {
                let g = engine.chargeGuards(v: p.v, i: p.i).map {
                    GuardInfo(name: $0.reg == Reg.ovp ? "ovp" : "ocp", value: $0.value, old: $0.old)
                }
                if !g.isEmpty { throw Refusal(code: "need_guards", guards: g) }
            }
            try engine.startCharge(ChargeParams(v: p.v, i: p.i, cutoff: p.cutoff, maxMin: p.maxMin, maxMah: p.maxMah),
                                   guards: p.guards ?? false)
        case "program.stop":
            engine.stopCharge()
        default:
            throw Refusal(code: "unknown_op")
        }
    }
}
