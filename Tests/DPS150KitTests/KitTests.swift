// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import DPS150Kit

final class KitTests: XCTestCase {
    func testKnownFrames() {
        XCTAssertEqual(frameSet(Reg.brightness, byte: 12), [0xF1, 0xB1, 0xD6, 0x01, 0x0C, 0xE3])
        XCTAssertEqual(frameSet(Reg.volume, byte: 9), [0xF1, 0xB1, 0xD7, 0x01, 0x09, 0xE1])
        XCTAssertEqual(frameSession(true), [0xF1, 0xC1, 0x00, 0x01, 0x01, 0x02])
        XCTAssertEqual(frameSession(false), [0xF1, 0xC1, 0x00, 0x01, 0x00, 0x01])
        XCTAssertEqual(frameBaud(), [0xF1, 0xB0, 0x00, 0x01, 0x05, 0x06])
    }

    func testParseModelNameAndResync() {
        let raw: [UInt8] = [0xF0, 0xA1, 0xDE, 0x07] + Array("DPS-150".utf8) + [0x8F]
        let p = FrameParser()
        var frames = p.feed([0x00, 0x13, 0xF0] + raw[..<5])   // garbage + an incomplete frame
        frames += p.feed(Array(raw[5...]))
        XCTAssertEqual(frames.count, 1)
        var s = DeviceState()
        XCTAssertNotNil(apply(frames[0], to: &s))
        XCTAssertEqual(s.model, "DPS-150")
    }

    func testMeasurementRoundtripAndBadChecksum() {
        var raw = buildFrame(Cmd.get, Reg.measurement, f32Bytes(4.2) + f32Bytes(0.5) + f32Bytes(2.1),
                             header: headerRX)
        var s = DeviceState()
        XCTAssertEqual(apply(FrameParser().feed(raw)[0], to: &s), .measurement)
        XCTAssertEqual(s.outVoltage!, 4.2, accuracy: 1e-6)
        XCTAssertEqual(s.outCurrent!, 0.5, accuracy: 1e-6)
        raw[raw.count - 1] ^= 0xFF
        let p = FrameParser()
        XCTAssertEqual(p.feed(raw), [])
        XCTAssertEqual(p.badChecksums, 1)
    }

    func testClientAgainstEmulator() throws {
        let fake = FakeDPS150()
        let lock = NSLock()
        var state = DeviceState()
        func s() -> DeviceState { lock.withLock { state } }
        let d = Device(fd: fake.clientFD,
                           onFrame: { f in lock.withLock { _ = apply(f, to: &state) } },
                           onError: { XCTFail($0) })
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(s().model, "DPS-150")
        XCTAssertEqual(s().presets.count, 6)
        d.setVoltage(4.2); d.setCurrent(0.3); d.setOutput(true)
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(s().outputOn)
        XCTAssertEqual(s().setVoltage!, 4.2, accuracy: 1e-4)
        XCTAssertEqual(s().outCurrent!, 0.3, accuracy: 1e-3)
        XCTAssertEqual(s().mode, "CC")
        d.setPreset(2, v: 7.5, a: 0.25)
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(s().presets[1].v, 7.5, accuracy: 1e-4)
        d.setOutput(false)
        d.close()   // must flush the queue before closing
        XCTAssertFalse(fake.outputOn)
        fake.close()
    }

    /// Runs ChargeController against the emulator on the main thread, as the app does.
    /// `tamper` lets a test feed the controller a distorted state.
    private func runCharge(speedup: Double, timeout: Double, maxMah: Double? = nil,
                           tamper: @escaping (inout DeviceState, Double) -> Void = { _, _ in })
        throws -> (msg: String, ok: Bool, outputOn: Bool) {
        let fake = FakeDPS150(speedup: speedup)
        let charger = ChargeController()
        var state = DeviceState()
        var result: (String, Bool)?
        let done = expectation(description: "finished")
        charger.onFinished = { result = ($0, $1); done.fulfill() }
        let t0 = monotonic()
        let d = Device(fd: fake.clientFD, onFrame: { f in
            DispatchQueue.main.async {
                guard let kind = apply(f, to: &state) else { return }
                var s = state
                tamper(&s, monotonic() - t0)
                charger.onUpdate(s, kind)
            }
        }, onError: { XCTFail($0) })
        charger.start(dev: d, meteringOn: false, v: 4.2, i: 0.4, cutoff: 0.08, maxMin: 240, maxMah: maxMah)
        wait(for: [done], timeout: timeout)
        d.close()
        let on = fake.outputOn
        fake.close()
        return (result!.0, result!.1, on)
    }

    func testFullChargeCycleStopsOnTaper() throws {
        let r = try runCharge(speedup: 1500, timeout: 60)
        XCTAssertTrue(r.ok, r.msg)
        XCTAssertTrue(r.msg.hasPrefix("Заряжено"), r.msg)
        XCTAssertFalse(r.outputOn, "после заряда выход должен быть выключен")
    }

    func testCapacityLimitStop() throws {
        let r = try runCharge(speedup: 1500, timeout: 30, maxMah: 100)
        XCTAssertTrue(r.ok, r.msg)
        XCTAssertTrue(r.msg.contains("стоп по ёмкости"), r.msg)
        XCTAssertFalse(r.outputOn)
    }

    func testOvervoltageEmergencyStop() throws {
        let r = try runCharge(speedup: 1, timeout: 10) { s, el in
            if el > 3 { s.outVoltage = 4.4 }
        }
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.msg.contains("аварийный стоп"), r.msg)
        XCTAssertFalse(r.outputOn)
    }

    func testProtectionEmergencyStop() throws {
        let r = try runCharge(speedup: 1, timeout: 10) { s, el in
            if el > 3 { s.protection = "OVP" }
        }
        XCTAssertFalse(r.ok)
        XCTAssertTrue(r.msg.contains("защита OVP"), r.msg)
        XCTAssertFalse(r.outputOn)
    }

    // ---- Engine ----------------------------------------------------------------

    /// An engine on the emulator with its own UserDefaults (limits and protBackup are stored there).
    private func makeEngine(speedup: Double = 60) -> (Engine, FakeDPS150, UserDefaults) {
        let suite = "dps150.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let fake = FakeDPS150(speedup: speedup)
        let e = Engine(defaults: defaults)
        e.connect(emulator: fake)
        return (e, fake, defaults)
    }

    private func waitUntil(_ timeout: Double, _ what: String, _ cond: () -> Bool) {
        let end = monotonic() + timeout
        while !cond() && monotonic() < end { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(cond(), what)
    }

    func testEngineCommandsLimitsEstop() throws {
        let (e, fake, _) = makeEngine()
        XCTAssertThrowsError(try Engine().set(v: 1)) { XCTAssertEqual($0 as? EngineError, .notConnected) }
        waitUntil(2, "dump") { e.snapshot.presets.count == 6 }

        e.limits = Limits(vmax: 5, imax: 1)
        XCTAssertThrowsError(try e.set(v: 6)) { XCTAssertEqual($0 as? EngineError, .limit) }
        XCTAssertThrowsError(try e.set(i: 1.5)) { XCTAssertEqual($0 as? EngineError, .limit) }
        XCTAssertThrowsError(try e.startCharge(ChargeParams(v: 8.4, i: 0.4, cutoff: 0.08, maxMin: 10), guards: false)) {
            XCTAssertEqual($0 as? EngineError, .limit)
        }
        try e.set(v: 4.2, i: 0.3)
        try e.setOutput(true)
        waitUntil(2, "output on") { fake.outputOn && e.snapshot.setVoltage == Double(Float(4.2)) }

        // a setpoint above a limit set later must not be switched on
        try e.setOutput(false)
        e.limits = Limits(vmax: 4)
        waitUntil(2, "output off") { !e.snapshot.outputOn }
        XCTAssertThrowsError(try e.setOutput(true)) { XCTAssertEqual($0 as? EngineError, .limit) }
        e.limits = Limits()
        try e.setOutput(true)
        waitUntil(2, "output on again") { fake.outputOn }

        // estop: a pile of queued commands (each waits 50 ms) must not delay it
        for k in 0..<20 { try e.set(v: 4.0 + Double(k) / 100) }
        let t = monotonic()
        e.estop()
        waitUntil(0.2, "estop within 200 ms") { !fake.outputOn }
        XCTAssertLessThan(monotonic() - t, 0.2)
        e.estop()   // idempotent
        e.disconnect()
        XCTAssertFalse(e.isConnected)
    }

    /// With the panel left to the user the session is opened only around each exchange; the
    /// device must still be read, obey commands, and take an emergency stop.
    func testPanelFreeStillReadsAndCommands() throws {
        let (e, fake, defaults) = makeEngine()
        waitUntil(2, "dump") { e.snapshot.presets.count == 6 }
        // switched over while connected…
        e.panelFree = true
        XCTAssertTrue(defaults.bool(forKey: "panelFree"))
        try e.set(v: 3.3, i: 0.2)
        try e.setOutput(true)
        waitUntil(3, "output on, panel free") { fake.outputOn && e.snapshot.setVoltage == Double(Float(3.3)) }
        e.estop()
        waitUntil(3, "estop, panel free") { !fake.outputOn }
        // …and from the start of a connection
        e.disconnect()
        e.connect(emulator: FakeDPS150())
        waitUntil(3, "dump, panel free from the start") { e.snapshot.presets.count == 6 }
        e.panelFree = false
        try e.set(v: 5)
        waitUntil(3, "back to a standing session") { e.snapshot.setVoltage == Double(Float(5)) }
    }

    func testEngineChargeBusyAndEstop() throws {
        let (e, fake, defaults) = makeEngine(speedup: 1500)
        var finished: [(String, Bool)] = []
        let lock = NSLock()
        e.subscribe(on: .global()) { if case .chargeFinished(let m, let ok, _) = $0 { lock.withLock { finished.append((m, ok)) } } }
        waitUntil(2, "dump") { e.snapshot.ovp != nil }

        let p = ChargeParams(v: 4.2, i: 0.4, cutoff: 0.08, maxMin: 240)
        XCTAssertEqual(e.chargeGuards(v: 4.2, i: 0.4).map(\.reg), [Reg.ovp, Reg.ocp])
        try e.startCharge(p, guards: true)
        XCTAssertTrue(e.isCharging)
        XCTAssertThrowsError(try e.set(v: 5)) { XCTAssertEqual($0 as? EngineError, .busy) }
        XCTAssertThrowsError(try e.setOutput(true)) { XCTAssertEqual($0 as? EngineError, .busy) }
        XCTAssertThrowsError(try e.setMetering(false)) { XCTAssertEqual($0 as? EngineError, .busy) }
        XCTAssertThrowsError(try e.startCharge(p, guards: false)) { XCTAssertEqual($0 as? EngineError, .busy) }

        // estop right away: the queued "output on" of the charge start must be dropped
        e.estop()
        XCTAssertFalse(e.isCharging)
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertFalse(fake.outputOn, "после estop выход не должен включиться")
        XCTAssertEqual(lock.withLock { finished.map(\.1) }, [false])

        // the pre-charge protections are remembered once and handed out once
        XCTAssertNotNil(defaults.dictionary(forKey: "protBackup")?[String(Reg.ovp)])
        XCTAssertEqual(e.takeProtBackup()[Reg.ovp], 31)
        XCTAssertFalse(e.hasProtBackup)

        // and a full charge through the engine still ends on the taper
        try e.startCharge(p, guards: false)
        waitUntil(60, "charge finished") { lock.withLock { finished.count == 2 } }
        XCTAssertTrue(lock.withLock { finished[1].1 }, lock.withLock { finished[1].0 })
        XCTAssertFalse(fake.outputOn)
        e.disconnect()
    }

    func testEngineLinkLossAbortsCharge() throws {
        let (e, fake, _) = makeEngine(speedup: 1)
        let lost = expectation(description: "lost")
        var events: [String] = []
        e.subscribe {
            switch $0 {
            case .chargeFinished(_, let ok, let byUser): events.append("finished \(ok) \(byUser)")
            case .closed: events.append("closed")
            case .lost(_, let wasCharging): events.append("lost \(wasCharging)"); lost.fulfill()
            default: break
            }
        }
        waitUntil(2, "dump") { e.snapshot.ovp != nil }
        try e.startCharge(ChargeParams(v: 4.2, i: 0.4, cutoff: 0.08, maxMin: 240), guards: false)
        fake.freeze()
        wait(for: [lost], timeout: 12)
        XCTAssertEqual(events, ["finished false false", "closed", "lost true"])
        XCTAssertFalse(e.isConnected)
        XCTAssertFalse(e.isCharging)
    }
}
