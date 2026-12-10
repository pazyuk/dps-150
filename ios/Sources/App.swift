// SPDX-License-Identifier: GPL-3.0-or-later
// DPS-150 Remote: a client of the bridge (docs/BRIDGE_API.md). All the logic and
// safety live on the bridge; this app shows the state and sends commands.
import AVFoundation
import DPSBridgeKit
import SwiftUI

func L(_ key: String, _ args: CVarArg...) -> String {
    let f = NSLocalizedString(key, comment: "")
    return args.isEmpty ? f : String(format: f, arguments: args)
}

func fmt(_ v: Double?, _ dec: Int) -> String { v.map { String(format: "%.\(dec)f", $0) } ?? "—" }

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

// the same palette as the Mac app
let cV = Color(hex: 0xf5c542)
let cI = Color(hex: 0x38c6f4)
let cP = Color(hex: 0xe86bd8)
let cOK = Color(hex: 0x3ecf6e)
let cBad = Color(hex: 0xff5a5a)
let cDim = Color(hex: 0x8a8f98)
let cOff = Color(hex: 0x2a2d33)
let cPanel = Color(hex: 0x15171b)
let cStop = Color(hex: 0xc0392b)
let cGo = Color(hex: 0x2e7d4f)

/// The saved bridges (pairing links, one per line) live in the Keychain.
enum Keychain {
    private static let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
                                                kSecAttrService: "dps150.bridge"]

    static func load() -> String? {
        var q = base
        q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    static func save(_ s: String?) {
        SecItemDelete(base as CFDictionary)
        guard let s else { return }
        var q = base
        q[kSecValueData] = Data(s.utf8)
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

/// Alarm sound: a two-tone beep synthesized into a WAV in memory. The .playback
/// category makes it heard with the mute switch on.
@MainActor enum Siren {
    private static var player: AVAudioPlayer?

    static func play() {
        if player == nil {
            let rate = 22_050, n = rate * 6 / 10
            var pcm = Data(capacity: n * 2)
            for k in 0..<n {
                let f = k < n / 2 ? 880.0 : 660.0
                let s = Int16(sin(Double(k) / Double(rate) * 2 * .pi * f) * 20_000)
                withUnsafeBytes(of: s.littleEndian) { pcm.append(contentsOf: $0) }
            }
            var wav = Data("RIFF".utf8)
            func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
            put(UInt32(36 + pcm.count)); wav.append(Data("WAVEfmt ".utf8))
            put(UInt32(16)); put(UInt16(1)); put(UInt16(1)); put(UInt32(rate)); put(UInt32(rate * 2)); put(UInt16(2)); put(UInt16(16))
            wav.append(Data("data".utf8)); put(UInt32(pcm.count)); wav.append(pcm)
            player = try? AVAudioPlayer(data: wav)
            player?.numberOfLoops = 3
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player?.currentTime = 0
        player?.play()
    }

    static func stop() { player?.stop() }
}

@MainActor @Observable final class AppState {
    /// Paired bridges and their clients (parallel arrays). All of them stay connected, so an
    /// alarm from a long charge on one bridge is heard while another one is on the screen.
    private(set) var bridges: [BridgeAddress] = []
    private(set) var clients: [BridgeClient] = []
    /// The bridge on the screen: the console, the plot and STOP in the header act on it.
    var current = UserDefaults.standard.integer(forKey: "current") {
        didSet { UserDefaults.standard.set(current, forKey: "current") }
    }
    /// The pairing screen is up to add one more bridge.
    var adding = false
    @ObservationIgnored private let idle = AppState.newClient()   // stands in while nothing is paired
    var client: BridgeClient { clients.indices.contains(current) ? clients[current] : idle }
    var address: BridgeAddress? { bridges.indices.contains(current) ? bridges[current] : nil }
    /// Full-screen notices: an alarm (red, with a siren) or the end of a charge (green). Each one
    /// stays until dismissed; the next in line shows up right after.
    private(set) var alarms: [(text: String, ok: Bool)] = []
    var alarm: (text: String, ok: Bool)? { alarms.first }
    var toast: String?
    var keepAwake = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepAwake, forKey: "keepAwake") }
    }
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// Why there is no link, in the system's own words. The client only retries and keeps no
    /// error, so "no link" on the screen cannot tell a name that was not found from a network
    /// closed to the app or a bridge that is not there. One attempt of our own is made for the
    /// bridge on the screen, and what it failed with is shown under the status.
    private(set) var linkError: String?

    init() {
        // `-bridge dpsbridge://…` on the command line (simulator, UI tests) wins over the saved ones
        let saved = UserDefaults.standard.string(forKey: "bridge") ?? Keychain.load() ?? ""
        for a in saved.split(whereSeparator: \.isNewline).compactMap({ BridgeAddress(link: String($0)) }) { add(a) }
        if !bridges.indices.contains(current) { current = 0 }
    }

    func forgetLinkError() { linkError = nil }

    /// One plain connection to the bridge on the screen, to learn why the client cannot make its own.
    func probeLink() async {
        guard client.link != .online, let a = address, let url = a.wsURL else {
            linkError = nil
            return
        }
        // Five seconds, not the default sixty: a bridge on the same network answers at once, and
        // a minute of waiting leaves the reason of the previous attempt on the screen.
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let ws = URLSession.shared.webSocketTask(with: request)
        ws.resume()
        defer { ws.cancel(with: .goingAway, reason: nil) }
        var why: String?
        do {
            // a hello without a token: the bridge answers it with a welcome, as a viewer
            try await ws.send(.string(#"{"t":"hello","client":"probe"}"#))
            _ = try await ws.receive()   // the bridge answers: the client's next attempt gets through
        } catch {
            let e = error as NSError
            why = "\(a.host):\(a.port) — \(e.localizedDescription) (\(e.domain) \(e.code))"
        }
        // The user may have switched bridges while this one was being asked: what was learnt
        // is about another bridge then, and saying it under this one would mislead.
        if address == a { linkError = why }
    }

    private static func newClient() -> BridgeClient {
        BridgeClient(clientName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
    }

    private func add(_ a: BridgeAddress) {
        let c = Self.newClient()
        c.onEvent = { [weak self, weak c] e in
            guard let self, let c else { return }
            // with several bridges every notice says which one it is about
            let who = bridges.count > 1 ? name(clients.firstIndex { $0 === c } ?? -1) + "\n" : ""
            if e.level == "alarm" {
                alarms.append((who + Self.text(e), false))
                Siren.play()
            } else if e.code == "charge_done" {
                alarms.append((who + L("Заряд завершён") + "\n" + e.msg, true))
            } else {
                show(who + Self.text(e))
            }
        }
        bridges.append(a)
        clients.append(c)
        c.connect(a)
    }

    private func save() { Keychain.save(bridges.isEmpty ? nil : bridges.map(\.link).joined(separator: "\n")) }

    func name(_ i: Int) -> String {
        guard bridges.indices.contains(i) else { return "" }
        return bridges[i].name ?? (clients[i].bridgeName.isEmpty ? bridges[i].host : clients[i].bridgeName)
    }

    /// Adds a bridge and shows it. A known one (same token, or same address) is updated in place:
    /// scanning its code again or following it to a new address must not make a second copy.
    func pair(_ a: BridgeAddress) {
        adding = false
        if let i = bridges.firstIndex(where: { a.token != nil && $0.token == a.token })
            ?? bridges.firstIndex(where: { $0.host == a.host && $0.port == a.port }) {
            bridges[i] = a
            clients[i].connect(a)
            current = i
        } else {
            add(a)
            current = bridges.count - 1
        }
        save()
    }

    /// Hands the network to a bridge that asked for it (`client.setup`), then follows it there.
    func setupWifi(ssid: String, pass: String) {
        Task {
            let client = client, address = address   // the user may switch bridges while this runs
            let host = client.setupHost
            let a = await client.wifi(ssid: ssid, pass: pass)
            guard a.ok else { return show(Self.text(a)) }
            show(L("Мост перезагружается и подключается к сети"))
            // The bridge leaves its access point; the client keeps knocking at the new address.
            if let host, var next = address {
                next.host = host
                pair(next)
            }
        }
    }

    /// The user's own name for the bridge on the screen; empty — back to the name the bridge reports.
    func rename(_ s: String) {
        guard bridges.indices.contains(current) else { return }
        bridges[current].name = s.trimmingCharacters(in: .whitespaces).isEmpty ? nil : s   // typed live: keep inner spaces
        save()
    }

    func forget() {
        guard bridges.indices.contains(current) else { return }
        clients[current].disconnect()
        bridges.remove(at: current)
        clients.remove(at: current)
        current = 0
        save()
    }

    func dismissAlarm() {
        if !alarms.isEmpty { alarms.removeFirst() }
        Siren.stop()
        if alarm?.ok == false { Siren.play() }   // the next one is an alarm too: sound it again
    }

    /// Runs a command; a refusal is shown as a toast.
    func run(_ cmd: @escaping @MainActor (BridgeClient) async -> Ack) {
        Task {
            let a = await cmd(client)
            if !a.ok { show(Self.text(a)) }
        }
    }

    func show(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { toast = nil }
        }
    }

    static func text(_ e: BridgeEvent) -> String {
        switch e.code {
        case "protection": L("Сработала защита %@", e.msg)
        case "link_lost": L("Мост потерял связь с прибором") + "\n" + e.msg
        case "charge_aborted": L("Заряд прерван") + "\n" + e.msg
        case "charge_stopped": L("Заряд остановлен")
        default: e.msg
        }
    }

    static func text(_ a: Ack) -> String {
        switch a.err {
        case "forbidden": L("Только просмотр: отсканируйте QR-код моста, чтобы управлять")
        case "offline": L("Нет связи с мостом")
        case "not_connected": L("Мост не подключён к прибору")
        case "limit": L("Выше мягкого лимита или пределов прибора")
        case "program_running": L("Идёт заряд — ручное управление заблокировано")
        default: a.msg ?? a.err ?? L("Команда не выполнена")
        }
    }
}

@main struct RemoteApp: App {
    @State private var app = AppState()

    var body: some Scene {
        WindowGroup {
            RootView(app: app)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    if let a = BridgeAddress(link: url.absoluteString) { app.pair(a) }
                }
                .onChange(of: app.client.link == .online && app.keepAwake, initial: true) { _, on in
                    UIApplication.shared.isIdleTimerDisabled = on   // the stand-by display must not go dark
                }
        }
    }
}
