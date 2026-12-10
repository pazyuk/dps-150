// SPDX-License-Identifier: GPL-3.0-or-later
// Engine: the single owner of the device (or of the emulator). Holds the device
// state, runs the charge, watches the link and enforces the soft limits. No UI:
// the Mac window and the bridge server are both just subscribers.
//
// Everything runs on one private serial queue. Public methods are synchronous
// and may be called from any thread — except from inside a subscriber callback
// delivered on a queue the engine is waiting for (use the default: async to main).
import Foundation

public let demoPort = "__demo__"

public enum EngineError: LocalizedError, Equatable {
    case notConnected
    case limit                 // above the soft limits; the engine never clamps silently
    case busy                  // a charge is running: manual control is rejected
    case protection(String)    // the device reports an active protection

    /// Stable code for the bridge API.
    public var code: String {
        switch self {
        case .notConnected: "not_connected"
        case .limit: "limit"
        case .busy: "program_running"
        case .protection: "protection"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notConnected: L("Прибор не подключён")
        case .limit: L("Значение выше мягкого лимита")
        case .busy: L("Идёт заряд — ручное управление заблокировано")
        case .protection(let p): L("На приборе активна защита %@ — заряд не начат.", p)
        }
    }
}

/// Soft limits: no command and no charge may exceed them. nil — no limit.
public struct Limits: Equatable {
    public var vmax: Double?
    public var imax: Double?
    public init(vmax: Double? = nil, imax: Double? = nil) {
        self.vmax = vmax
        self.imax = imax
    }
}

public struct ChargeParams {
    public var v: Double
    public var i: Double
    public var cutoff: Double
    public var maxMin: Double
    public var maxMah: Double?
    public init(v: Double, i: Double, cutoff: Double, maxMin: Double, maxMah: Double? = nil) {
        self.v = v
        self.i = i
        self.cutoff = cutoff
        self.maxMin = maxMin
        self.maxMah = maxMah
    }
}

/// A protection threshold worth writing for the time of a charge (hardware safeguard).
public struct ChargeGuard: Equatable {
    public let reg: UInt8
    public let value: Double
    public let old: Double
}

public final class Engine {
    public enum Event {
        case opened(demo: Bool)
        case closed
        /// After every applied frame: the full state, what the frame updated and its register.
        case frame(DeviceState, UpdateKind, reg: UInt8)
        case silent                              // no data from the device for over 3 s
        case lost(String, wasCharging: Bool)     // link lost; `.closed` has already been sent
        case limitsChanged
        case chargeStatus(String)
        /// byUser: stopped on request (stop, output off, estop, disconnect) — not an alarm.
        case chargeFinished(String, ok: Bool, byUser: Bool)
    }

    private let q = DispatchQueue(label: "dps150.engine")
    private let defaults: UserDefaults
    private let timer: DispatchSourceTimer
    private let charger = ChargeController()
    private var subs: [(DispatchQueue, (Event) -> Void)] = []
    private var dev: Device?
    private var fake: FakeDPS150?
    private var serial: String?   // USB serial number of the connected unit, see deviceSerial
    private var gen = 0          // filters out frames from a previous connection
    private var state = DeviceState()
    private var activity: NSObjectProtocol?
    private var userStop = false   // the charge is being stopped on request, see stopCharge(_:)

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        timer = DispatchSource.makeTimerSource(queue: q)
        charger.onStatus = { [unowned self] in emit(.chargeStatus($0)) }
        charger.onFinished = { [unowned self] msg, ok in
            if let activity { ProcessInfo.processInfo.endActivity(activity) }
            activity = nil
            dev?.setPanelFree(storedPanelFree)   // the charge held the session open, see startCharge
            emit(.chargeFinished(msg, ok: ok, byUser: userStop))
        }
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [unowned self] in poll() }
        timer.resume()
    }

    deinit {
        timer.cancel()
        close()
    }

    /// Events are delivered asynchronously on `queue`, in order.
    // ponytail: no unsubscribe and no backpressure (a stuck subscriber queue grows).
    // Add both when subscribers start to come and go.
    public func subscribe(on queue: DispatchQueue = .main, _ handler: @escaping (Event) -> Void) {
        q.sync { subs.append((queue, handler)) }
    }

    private func emit(_ e: Event) {
        for (queue, handler) in subs { queue.async { handler(e) } }
    }

    public var snapshot: DeviceState { q.sync { state } }
    public var isConnected: Bool { q.sync { dev != nil } }
    /// The USB serial number of the connected unit: what tells one DPS-150 from another, and
    /// what its pairing secret is made from. nil when nothing is connected, and for a device
    /// that reports none (the emulator, a port that is not USB).
    public var deviceSerial: String? { q.sync { serial } }
    public var isCharging: Bool { q.sync { charger.active } }

    // ---- connection ----------------------------------------------------------

    /// `demoPort` connects the emulator. Throws what `Device` throws (SerialError).
    public func connect(port: String) throws {
        if port == demoPort { return connect(emulator: FakeDPS150()) }
        try q.sync {
            close()
            let cb = callbacks()
            dev = try Device(port: port, panelFree: storedPanelFree, onFrame: cb.frame, onError: cb.error)
            serial = usbSerialNumber(ofPort: port)
            emit(.opened(demo: false))
        }
    }

    /// The engine takes ownership of the emulator and closes it on disconnect.
    /// `serial` stands in for the USB serial number the emulator does not have (tests).
    public func connect(emulator: FakeDPS150, serial: String? = nil) {
        q.sync {
            close()
            let cb = callbacks()
            fake = emulator
            self.serial = serial
            dev = Device(fd: emulator.clientFD, panelFree: storedPanelFree, onFrame: cb.frame, onError: cb.error)
            emit(.opened(demo: true))
        }
    }

    /// Stops the charge (output off) and closes the port.
    public func disconnect() { q.sync { close(byUser: true) } }

    private func callbacks() -> (frame: (Frame) -> Void, error: (String) -> Void) {
        gen += 1
        let g = gen
        return ({ [weak self] f in self?.q.async { if self?.gen == g { self?.onFrame(f) } } },
                { [weak self] m in self?.q.async { if self?.gen == g { self?.lost(m) } } })
    }

    private func close(byUser: Bool = false) {
        guard let dev else { return }
        if byUser {
            stopCharge(L("Отключение от прибора — заряд остановлен"))
        } else if charger.active {
            charger.stop(L("Отключение от прибора — заряд остановлен"), ok: false)
        }
        gen += 1
        dev.close()   // flushes the queue (including "output off") and closes the session
        self.dev = nil
        fake?.close()
        fake = nil
        serial = nil
        state = DeviceState()
        emit(.closed)
    }

    private func lost(_ msg: String) {
        let wasCharging = charger.active
        close()
        emit(.lost(msg, wasCharging: wasCharging))
    }

    private func poll() {
        guard let dev else { return }
        dev.refresh()   // catch changes made with the knob on the device
        let silent = monotonic() - dev.lastRx
        if silent > 3 { emit(.silent) }
        // The device sends telemetry every 0.5 s. If it is silent, the auto-stop is blind.
        if charger.active && silent > 5 { lost(L("Прибор не отвечает больше 5 с")) }
    }

    private func onFrame(_ f: Frame) {
        guard let kind = apply(f, to: &state) else { return }
        emit(.frame(state, kind, reg: f.reg))
        charger.onUpdate(state, kind)
    }

    // ---- soft limits ---------------------------------------------------------

    /// Leave the device's own buttons and knob working: the session with it is opened only
    /// around each exchange instead of being held (see `Device`). The readings then come every
    /// two seconds instead of twice a second, and the lock on the device's screen blinks.
    /// A charge holds the session open regardless — its automatic stop needs every reading —
    /// and gives the panel back when it ends.
    public var panelFree: Bool {
        get { q.sync { storedPanelFree } }
        set {
            q.sync {
                storedPanelFree = newValue
                dev?.setPanelFree(newValue && !charger.active)
            }
        }
    }

    private var storedPanelFree: Bool {
        get { defaults.bool(forKey: "panelFree") }
        set { defaults.set(newValue, forKey: "panelFree") }
    }

    public var limits: Limits {
        get { q.sync { storedLimits } }
        set {
            q.sync {
                storedLimits = newValue
                emit(.limitsChanged)
            }
        }
    }

    private var storedLimits: Limits {
        get {
            // absent key reads as 0 — "no limit"
            let v = defaults.double(forKey: "limitV"), i = defaults.double(forKey: "limitI")
            return Limits(vmax: v > 0 ? v : nil, imax: i > 0 ? i : nil)
        }
        set {
            defaults.set(newValue.vmax ?? 0, forKey: "limitV")
            defaults.set(newValue.imax ?? 0, forKey: "limitI")
        }
    }

    /// Also the trust boundary for values coming from the network: no NaN, nothing
    /// negative, nothing beyond what a DPS-150 can do at all (30 V, 5.1 A).
    private func check(v: Double?, i: Double?) throws {
        if let v, !(0...30).contains(v) { throw EngineError.limit }
        if let i, !(0...5.1).contains(i) { throw EngineError.limit }
        let l = storedLimits
        if let v, let m = l.vmax, v > m + 1e-6 { throw EngineError.limit }
        if let i, let m = l.imax, i > m + 1e-6 { throw EngineError.limit }
    }

    // ---- commands ------------------------------------------------------------

    private func device() throws -> Device {
        guard let dev else { throw EngineError.notConnected }
        return dev
    }

    private func manual() throws -> Device {
        let dev = try device()
        guard !charger.active else { throw EngineError.busy }
        return dev
    }

    public func set(v: Double? = nil, i: Double? = nil) throws {
        try q.sync {
            let dev = try manual()
            try check(v: v, i: i)
            if let v { dev.setVoltage(v) }
            if let i { dev.setCurrent(i) }
        }
    }

    /// Switching the output off during a charge aborts the charge.
    public func setOutput(_ on: Bool) throws {
        try q.sync {
            let dev = try device()
            if charger.active {
                guard !on else { throw EngineError.busy }
                return stopCharge(L("Выход выключен вручную — заряд прерван"))
            }
            // setpoints dialed in with the knob (or older than the limits) count too
            if on { try check(v: state.setVoltage, i: state.setCurrent) }
            dev.setOutput(on)
        }
    }

    /// Emergency stop: output off ahead of everything queued, the charge is aborted. Idempotent.
    public func estop() {
        q.sync {
            dev?.estop()
            stopCharge(L("Аварийный стоп"))
        }
    }

    /// Not during a charge: the capacity stop counts on the meter.
    public func setMetering(_ on: Bool) throws { try q.sync { try manual().setMetering(on) } }

    /// n = 1...6
    public func savePreset(_ n: Int, v: Double, i: Double) throws {
        try q.sync {
            guard (1...6).contains(n) else { return }
            try device().setPreset(n, v: v, a: i)
        }
    }

    public func setProtection(_ reg: UInt8, _ value: Double) throws {
        try q.sync {
            guard (Reg.ovp...Reg.lvp).contains(reg) else { return }
            try device().set(reg, value)
        }
    }

    public func setBrightness(_ v: Int) throws { try q.sync { try device().set(Reg.brightness, byte: UInt8(clamping: v)) } }
    public func setVolume(_ v: Int) throws { try q.sync { try device().set(Reg.volume, byte: UInt8(clamping: v)) } }

    // ---- charging ------------------------------------------------------------

    /// OVP/OCP to write before a charge. Too high — no safeguard; too low (left over from a
    /// previous charge) — it trips at once. In CC the device itself holds the current,
    /// the 0.2 A margin covers measurement noise.
    public func chargeGuards(v: Double, i: Double) -> [ChargeGuard] { q.sync { guards(v, i) } }

    private func guards(_ v: Double, _ i: Double) -> [ChargeGuard] {
        var g: [ChargeGuard] = []
        if let ovp = state.ovp, ovp > v + 1.0 || ovp < v + 0.2 {
            g.append(ChargeGuard(reg: Reg.ovp, value: v + 0.3, old: ovp))
        }
        if let ocp = state.ocp, ocp > i + 0.5 || ocp < i + 0.1 {
            g.append(ChargeGuard(reg: Reg.ocp, value: i + 0.2, old: ocp))
        }
        return g
    }

    /// The protections as they were before a charge wrote its own (key — register number).
    /// Kept in UserDefaults so that the reminder survives an app restart.
    private var protBackup: [String: Double] {
        get { defaults.dictionary(forKey: "protBackup") as? [String: Double] ?? [:] }
        set { defaults.set(newValue, forKey: "protBackup") }
    }

    public var hasProtBackup: Bool { q.sync { !protBackup.isEmpty } }

    /// Returns the saved pre-charge protections and forgets them (the client asks once).
    public func takeProtBackup() -> [UInt8: Double] {
        q.sync {
            let b = protBackup
            protBackup = [:]
            return Dictionary(uniqueKeysWithValues: b.compactMap { k, v in UInt8(k).map { ($0, v) } })
        }
    }

    /// guards: write `chargeGuards` first (the client asks the user).
    public func startCharge(_ p: ChargeParams, guards writeGuards: Bool) throws {
        try q.sync {
            let dev = try manual()
            if let prot = state.protection, !prot.isEmpty { throw EngineError.protection(prot) }
            try check(v: p.v, i: p.i)
            if writeGuards {
                var backup = protBackup
                for g in guards(p.v, p.i) {
                    // on a repeated charge do not overwrite the original value with a charging one
                    if backup[String(g.reg)] == nil { backup[String(g.reg)] = g.old }
                    dev.set(g.reg, g.value)
                }
                protBackup = backup
            }
            // The auto-stop watches every reading, and those come twice a second only into a
            // standing session: for the length of the charge the panel is locked whatever the setting.
            dev.setPanelFree(false)
            // The auto-stop is in software: keep the system from putting the Mac or the app (App Nap) to sleep.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Заряд АКБ")
            charger.start(dev: dev, meteringOn: state.meteringOn, v: p.v, i: p.i, cutoff: p.cutoff,
                          maxMin: p.maxMin, maxMah: p.maxMah)
        }
    }

    public func stopCharge() { q.sync { stopCharge(L("Остановлено пользователем")) } }

    /// A stop somebody asked for: reported with byUser, so that clients do not raise an alarm.
    private func stopCharge(_ msg: String) {
        guard charger.active else { return }
        userStop = true
        charger.stop(msg, ok: false)
        userStop = false
    }
}
