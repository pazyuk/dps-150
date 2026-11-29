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

/// The saved bridge (address + pairing token) lives in the Keychain.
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
    let client = BridgeClient(clientName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
    private(set) var address: BridgeAddress?
    /// Full-screen notice until dismissed: an alarm (red, with a siren) or the end of a charge (green).
    var alarm: (text: String, ok: Bool)?
    var toast: String?
    var keepAwake = UserDefaults.standard.object(forKey: "keepAwake") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keepAwake, forKey: "keepAwake") }
    }
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    init() {
        client.onEvent = { [weak self] e in
            if e.level == "alarm" {
                self?.alarm = (Self.text(e), false)
                Siren.play()
            } else if e.code == "charge_done" {
                self?.alarm = (L("Заряд завершён") + "\n" + e.msg, true)
            } else {
                self?.show(Self.text(e))
            }
        }
        // `-bridge dpsbridge://…` on the command line (simulator, UI tests) wins over the saved one
        if let a = (UserDefaults.standard.string(forKey: "bridge") ?? Keychain.load()).flatMap(BridgeAddress.init(link:)) {
            address = a
            client.connect(a)
        }
    }

    func pair(_ a: BridgeAddress) {
        Keychain.save(a.link)
        address = a
        client.connect(a)
    }

    /// Hands the network to a bridge that asked for it (`client.setup`), then follows it there.
    func setupWifi(ssid: String, pass: String) {
        Task {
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

    func forget() {
        client.disconnect()
        Keychain.save(nil)
        address = nil
    }

    func dismissAlarm() {
        alarm = nil
        Siren.stop()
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
