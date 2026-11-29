// SPDX-License-Identifier: GPL-3.0-or-later
// Bridge API v1 messages: JSON objects over a WebSocket, one per text frame, the
// kind is in "t". The contract is docs/BRIDGE_API.md — the server (Mac, later ESP32)
// and every client share these models. New fields may be added without a version
// bump; unknown fields and unknown "t" are ignored.
import Foundation

public let bridgeAPIVersion = 1
public let bridgeService = "_dpsbridge._tcp"
public let bridgeDefaultPort: UInt16 = 8150

/// One measurement, ~2 Hz.
public struct Telemetry: Codable, Equatable {
    public var ts: Double          // epoch, ms
    public var v: Double
    public var i: Double
    public var p: Double
    public var mode: String?       // "CC" / "CV"
    public var vin: Double?
    public var temp: Double?
    public var ah: Double?
    public var wh: Double?

    public init(ts: Double, v: Double, i: Double, p: Double, mode: String? = nil, vin: Double? = nil,
                temp: Double? = nil, ah: Double? = nil, wh: Double? = nil) {
        self.ts = ts; self.v = v; self.i = i; self.p = p
        self.mode = mode; self.vin = vin; self.temp = temp; self.ah = ah; self.wh = wh
    }
}

/// Everything that is not telemetry. Always sent whole.
public struct BridgeState: Codable, Equatable {
    public var connected = false       // the bridge has the device open
    public var model: String?
    public var hw: String?
    public var fw: String?
    public var vset: Double?
    public var iset: Double?
    public var output = false
    public var protection: String?     // "" — OK, "OVP" …; nil — not known yet
    public var presets: [[Double]] = []   // M1…M6 as [v, i]; empty until the first dump
    public var ovp: Double?
    public var ocp: Double?
    public var opp: Double?
    public var otp: Double?
    public var lvp: Double?
    public var brightness: Int?
    public var volume: Int?
    public var metering = false
    public var vmaxDev: Double?        // what the device can give now (depends on its input)
    public var imaxDev: Double?
    public var limitV: Double?         // soft limits of the bridge; nil — none
    public var limitI: Double?
    public init() {}
}

/// The running automation. For now the only kind is "charge".
public struct ProgramStatus: Codable, Equatable {
    public var kind = "charge"
    public var state = "idle"          // idle / running / done / aborted
    public var msg = ""                // human-readable, in the language of the bridge
    public init() {}
    public init(state: String, msg: String) {
        self.state = state
        self.msg = msg
    }
}

public struct BridgeEvent: Codable, Equatable {
    public var ts: Double              // epoch, ms
    public var level: String           // info / warn / alarm
    public var code: String            // protection, link_lost, charge_done, charge_aborted
    public var msg: String
    public init(ts: Double, level: String, code: String, msg: String) {
        self.ts = ts; self.level = level; self.code = code; self.msg = msg
    }
}

public struct Welcome: Codable, Equatable {
    public var v: Int
    public var name: String            // of the bridge
    public var role: String            // control / view
    /// The bridge has no network yet (a standalone bridge reached through its own access
    /// point): the client should offer to configure Wi-Fi with the "wifi" command.
    public var setup: Bool?
    /// Where the bridge will be once it has joined the network, e.g. "dps-bridge-a1b2.local".
    public var host: String?
    public init(v: Int, name: String, role: String, setup: Bool? = nil, host: String? = nil) {
        self.v = v; self.name = name; self.role = role; self.setup = setup; self.host = host
    }
}

public struct History: Codable, Equatable {
    public var tm: [Telemetry]
    public init(tm: [Telemetry]) { self.tm = tm }
}

/// A protection threshold the bridge suggests writing before a charge.
public struct GuardInfo: Codable, Equatable {
    public var name: String            // ovp / ocp
    public var value: Double
    public var old: Double
    public init(name: String, value: Double, old: Double) {
        self.name = name; self.value = value; self.old = old
    }
}

public struct Ack: Codable, Equatable {
    public var id: Int
    public var ok: Bool
    public var err: String?            // stable code: limit, program_running, need_confirm, …
    public var msg: String?            // human-readable, in the language of the bridge
    public var guards: [GuardInfo]?    // with err == "need_guards"
    public init(id: Int, ok: Bool, err: String? = nil, msg: String? = nil, guards: [GuardInfo]? = nil) {
        self.id = id; self.ok = ok; self.err = err; self.msg = msg; self.guards = guards
    }
}

// ---- bridge -> client ------------------------------------------------------

public enum ServerMsg: Codable, Equatable {
    case welcome(Welcome)
    case state(BridgeState)
    case tm(Telemetry)
    case history(History)
    case event(BridgeEvent)
    case program(ProgramStatus)
    case ack(Ack)
    case ping

    private enum K: String, CodingKey { case t }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .t) {
        case "welcome": self = .welcome(try Welcome(from: d))
        case "state": self = .state(try BridgeState(from: d))
        case "tm": self = .tm(try Telemetry(from: d))
        case "history": self = .history(try History(from: d))
        case "event": self = .event(try BridgeEvent(from: d))
        case "program": self = .program(try ProgramStatus(from: d))
        case "ack": self = .ack(try Ack(from: d))
        case "ping": self = .ping
        case let t: throw DecodingError.dataCorruptedError(forKey: .t, in: c, debugDescription: "unknown t: \(t)")
        }
    }

    public func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: K.self)
        func put(_ t: String, _ body: Encodable? = nil) throws {
            try c.encode(t, forKey: .t)
            try body?.encode(to: e)   // the payload fields land next to "t"
        }
        switch self {
        case .welcome(let x): try put("welcome", x)
        case .state(let x): try put("state", x)
        case .tm(let x): try put("tm", x)
        case .history(let x): try put("history", x)
        case .event(let x): try put("event", x)
        case .program(let x): try put("program", x)
        case .ack(let x): try put("ack", x)
        case .ping: try put("ping")
        }
    }
}

// ---- client -> bridge ------------------------------------------------------

/// program.start payload. type == "charge": CC/CV charge with automatic cutoff.
public struct Program: Codable, Equatable {
    public var type = "charge"
    public var v: Double
    public var i: Double
    public var cutoff: Double          // A: stop when the CV current stays below
    public var maxMin: Double          // timeout, minutes
    public var maxMah: Double?         // stop on accumulated capacity (NiMH)
    public var guards: Bool?           // write the suggested OVP/OCP; nil — ask (err need_guards)
    public init(v: Double, i: Double, cutoff: Double, maxMin: Double, maxMah: Double? = nil, guards: Bool? = nil) {
        self.v = v; self.i = i; self.cutoff = cutoff; self.maxMin = maxMin
        self.maxMah = maxMah; self.guards = guards
    }
}

/// One flat object for "hello" and for every command — easy to build by hand and to parse in C.
public struct ClientMsg: Codable, Equatable {
    public var t: String               // hello / cmd
    public var v: Double?              // hello: API version; set, preset.save: volts
    public var client: String?
    public var token: String?
    public var id: Int?
    public var op: String?
    public var i: Double?
    public var on: Bool?
    public var confirm: Bool?
    public var n: Int?
    public var ovp: Double?
    public var ocp: Double?
    public var opp: Double?
    public var otp: Double?
    public var lvp: Double?
    public var vmax: Double?
    public var imax: Double?
    public var brightness: Int?
    public var volume: Int?
    public var program: Program?
    public var ssid: String?           // wifi
    public var pass: String?

    public init(t: String) { self.t = t }

    public static func hello(client: String, token: String?) -> ClientMsg {
        var m = ClientMsg(t: "hello")
        m.v = Double(bridgeAPIVersion)
        m.client = client
        m.token = token
        return m
    }

    /// `fill` sets the parameters; `id` is assigned by the sender.
    public static func cmd(_ op: String, _ fill: (inout ClientMsg) -> Void = { _ in }) -> ClientMsg {
        var m = ClientMsg(t: "cmd")
        m.op = op
        fill(&m)
        return m
    }
}

/// What the pairing QR code and a saved bridge hold: dpsbridge://host:8150?token=…&name=…
public struct BridgeAddress: Equatable, Codable, Hashable {
    public var host: String
    public var port: UInt16
    public var token: String?
    public var name: String?

    public init(host: String, port: UInt16 = bridgeDefaultPort, token: String? = nil, name: String? = nil) {
        self.host = host; self.port = port; self.token = token; self.name = name
    }

    public init?(link: String) {
        guard let c = URLComponents(string: link), c.scheme == "dpsbridge", let host = c.host, !host.isEmpty else { return nil }
        let q = { name in c.queryItems?.first { $0.name == name }?.value }
        self.init(host: host, port: c.port.flatMap(UInt16.init(exactly:)) ?? bridgeDefaultPort,
                  token: q("token"), name: q("name"))
    }

    public var link: String {
        var c = URLComponents()
        c.scheme = "dpsbridge"
        c.host = host
        c.port = Int(port)
        c.queryItems = [token.map { URLQueryItem(name: "token", value: $0) },
                        name.map { URLQueryItem(name: "name", value: $0) }].compactMap { $0 }
        return c.string ?? ""
    }

    public var wsURL: URL? {
        var c = URLComponents()
        c.scheme = "ws"
        c.host = host
        c.port = Int(port)
        c.path = "/ws"
        return c.url
    }
}
