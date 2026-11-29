// SPDX-License-Identifier: GPL-3.0-or-later
// Bridge API v1 conformance: scenarios from docs/BRIDGE_API.md run through the real
// client against a bridge. By default the bridge is started here on the emulator.
// To accept another implementation (ESP32):
//   BRIDGE_URL='dpsbridge://host:8150?token=…' swift test --filter BridgeTests
// (the device behind it must be a DPS-150 with nothing dangerous on the output).
import DPS150Kit
import DPSBridgeKit
import XCTest

@MainActor final class BridgeTests: XCTestCase {
    private var engine: Engine?
    private var server: BridgeServer?
    private var fake: FakeDPS150?
    private var address = BridgeAddress(host: "127.0.0.1")

    override func setUp() async throws {
        if let link = ProcessInfo.processInfo.environment["BRIDGE_URL"] {
            address = try XCTUnwrap(BridgeAddress(link: link), "BRIDGE_URL")
            return
        }
        let suite = "dps150.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let fake = FakeDPS150()
        let engine = Engine(defaults: defaults)
        engine.connect(emulator: fake)
        let server = BridgeServer(engine: engine, defaults: defaults)
        var port: UInt16?
        server.onStatus = { port = $0.port }
        server.start(port: 0, name: nil)
        try await until(3, "bridge is listening") { port != nil }
        address = BridgeAddress(host: "127.0.0.1", port: port!, token: server.token)
        (self.engine, self.server, self.fake) = (engine, server, fake)
    }

    override func tearDown() async throws {
        server?.stop()
        engine?.disconnect()
    }

    private func until(_ timeout: Double, _ what: String, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(cond(), what)
    }

    private func client(token: Bool = true) async throws -> BridgeClient {
        let c = BridgeClient(clientName: "tests")
        var a = address
        if !token { a.token = nil }
        c.connect(a)
        addTeardownBlock { await c.disconnect() }
        try await until(5, "welcome + state") { c.link == .online && c.state.presets.count == 6 }
        return c
    }

    func testHelloStateTelemetryHistory() async throws {
        let c = try await client()
        XCTAssertEqual(c.role, "control")
        XCTAssertTrue(c.state.connected)
        XCTAssertEqual(c.state.model, "DPS-150")
        XCTAssertNotNil(c.state.ovp)
        try await until(3, "telemetry") { c.tm != nil && c.history.count >= 2 }
        XCTAssertEqual(Date().timeIntervalSince1970 * 1000, c.tm!.ts, accuracy: 5000)

        // a second client gets what it missed as history
        let late = try await client()
        try await until(3, "history on hello") { late.history.count >= 2 }
        XCTAssertEqual(late.history.first?.ts, c.history.first?.ts)
    }

    func testViewRoleCannotControl() async throws {
        let c = try await client(token: false)
        XCTAssertEqual(c.role, "view")
        let ack = await c.set(v: 3.3)
        XCTAssertEqual(ack.err, "forbidden")
        let stop = await c.estop()
        XCTAssertEqual(stop.err, "forbidden")
    }

    func testCommandsAndTwoClients() async throws {
        let a = try await client(), b = try await client()
        var ack = await a.limits(vmax: nil, imax: nil)
        XCTAssertTrue(ack.ok)
        ack = await a.set(v: 3.3, i: 0.25)
        XCTAssertTrue(ack.ok, ack.err ?? "")
        try await until(3, "both clients see the setpoints") {
            a.state.vset == Double(Float(3.3)) && b.state.vset == Double(Float(3.3)) && b.state.iset == 0.25
        }

        ack = await b.output(true)
        XCTAssertTrue(ack.ok, ack.err ?? "")
        try await until(3, "both clients see the output") { a.state.output && b.state.output }

        // soft limits: a refusal, never a silent clamp
        ack = await a.limits(vmax: 5, imax: nil)
        XCTAssertTrue(ack.ok)
        try await until(3, "limits in state") { b.state.limitV == 5 }
        ack = await b.set(v: 6)
        XCTAssertEqual(ack.err, "limit")
        ack = await a.limits(vmax: nil, imax: nil)
        try await until(3, "limits cleared") { b.state.limitV == nil }

        // garbage from the network
        ack = await a.set(v: -1)
        XCTAssertEqual(ack.err, "bad_value")
        ack = await a.set(v: 1000)
        XCTAssertEqual(ack.err, "limit")
        ack = await a.send(.cmd("no.such.op"))
        XCTAssertEqual(ack.err, "unknown_op")

        // above 5.5 V the output needs a confirmation
        ack = await a.output(false)
        ack = await a.set(v: 9)
        try await until(3, "9 V set, output off") { a.state.vset == 9 && !a.state.output }
        ack = await a.output(true)
        XCTAssertEqual(ack.err, "need_confirm")
        ack = await a.output(true, confirm: true)
        XCTAssertTrue(ack.ok)
        try await until(3, "output on") { b.state.output }

        // estop: off within 200 ms, measured at the client that did not send it
        let t = Date()
        ack = await a.estop()
        XCTAssertTrue(ack.ok)
        try await until(0.2, "estop within 200 ms") { self.fake.map { !$0.outputOn } ?? !b.state.output }
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
        try await until(3, "clients see output off") { !a.state.output && !b.state.output }
        ack = await a.set(v: 3.3)
    }

    /// A bridge that lives on a computer has nothing to set up. Never run against a real
    /// standalone bridge: there "wifi" would reconfigure it.
    func testNoWifiSetupOnAComputer() async throws {
        guard server != nil else { return }
        let c = try await client()
        XCTAssertFalse(c.setup)
        let ack = await c.wifi(ssid: "x", pass: "y")
        XCTAssertEqual(ack.err, "unknown_op")
    }

    func testChargeProgram() async throws {
        let c = try await client()
        var events: [String] = []
        c.onEvent = { events.append($0.code) }
        var p = Program(v: 4.2, i: 0.4, cutoff: 0.08, maxMin: 240)
        var ack = await c.startCharge(p)
        XCTAssertEqual(ack.err, "need_guards")
        XCTAssertEqual(ack.guards?.map(\.name), ["ovp", "ocp"])
        p.guards = false
        ack = await c.startCharge(p)
        XCTAssertTrue(ack.ok, ack.err ?? "")
        try await until(3, "program running") { c.program.state == "running" }
        ack = await c.set(v: 5)
        XCTAssertEqual(ack.err, "program_running")
        ack = await c.stopProgram()
        XCTAssertTrue(ack.ok)
        try await until(3, "program aborted") { c.program.state == "aborted" && events == ["charge_stopped"] }
        try await until(3, "output off") { !c.state.output }
    }

    func testReconnect() async throws {
        guard let server, let port = address.port as UInt16? else { return }
        let c = try await client()
        server.stop()
        try await until(8, "client notices the bridge is gone") { c.link != .online }
        let dead = await c.set(v: 1)
        XCTAssertEqual(dead.err, "offline")
        server.start(port: port, name: nil)
        try await until(15, "client is back by itself") { c.link == .online }
    }
}
