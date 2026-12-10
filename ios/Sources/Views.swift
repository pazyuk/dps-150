// SPDX-License-Identifier: GPL-3.0-or-later
// Screens: the console (big readouts, output, setpoints, presets) and the plot.
// Regular size (iPad): sized for a tablet on a stand — read from 1.5–2 m, hit targets of
// 60 pt and more. Compact size (iPhone, iPad in Split View): the same screens, smaller,
// nothing scrolls — the presets move behind a button.
import Charts
import DPSBridgeKit
import SwiftUI

/// A standalone bridge reached through its own access point asks for the home network.
struct WifiSetupView: View {
    let app: AppState
    @State private var ssid = ""
    @State private var pass = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Имя сети", text: $ssid).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Пароль", text: $pass)
                } footer: {
                    Text("Мост ещё не в вашей сети Wi-Fi. Он сохранит её, перезагрузится и подключится; приложение найдёт его само, когда телефон вернётся в эту же сеть.")
                }
                Button("Подключить мост к сети") {
                    app.setupWifi(ssid: ssid.trimmingCharacters(in: .whitespaces), pass: pass)
                    dismiss()
                }
                .disabled(ssid.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .navigationTitle("Wi-Fi моста")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Позже") { dismiss() } } }
        }
    }
}

struct RootView: View {
    let app: AppState
    @State private var settings = false
    @State private var wifiLater = false   // "not now" for this bridge
    @AppStorage("tab") private var tab = 0
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.verticalSizeClass) private var vsc

    private var c: BridgeClient { app.client }
    private var compact: Bool { hsc == .compact || vsc == .compact }

    var body: some View {
        Group {
            if app.address == nil || app.adding {
                PairView(app: app)
            } else {
                VStack(spacing: 0) {
                    header
                    TabView(selection: $tab) {
                        ConsoleView(app: app).tabItem { Label("Пульт", systemImage: "dial.medium") }.tag(0)
                        PlotView(app: app).tabItem { Label("График", systemImage: "chart.xyaxis.line") }.tag(1)
                    }
                    .id(app.current)   // another bridge: drop open keypads and the frozen plot
                }
                .background(Color.black)
            }
        }
        .overlay(alignment: .bottom) {
            if let t = app.toast {
                Text(t).font(.title3.weight(.semibold)).padding(.horizontal, 24).padding(.vertical, 14)
                    .background(cOff, in: Capsule()).overlay(Capsule().stroke(cV, lineWidth: 2))
                    .padding(.bottom, 90).transition(.opacity)
            }
        }
        .animation(.default, value: app.toast)
        .overlay {
            if let a = app.alarm {
                AlarmView(text: a.text + (app.alarms.count > 1 ? "\n" + L("Ещё уведомлений: %d", app.alarms.count - 1) : ""),
                          ok: a.ok) { app.dismissAlarm() }
                    .id(app.alarms.count)   // a fresh view for the next notice
            }
        }
        .sheet(isPresented: $settings) { SettingsView(app: app) }
        .sheet(isPresented: Binding(
            get: { c.link == .online && c.setup && c.role == "control" && !wifiLater },
            set: { if !$0 { wifiLater = true } })) { WifiSetupView(app: app) }
        .onChange(of: app.address) { wifiLater = false }
    }

    /// Link status on the left; the emergency STOP always in the same corner, on every screen.
    private var header: some View {
        let offline = c.link != .online
        // On a phone the header is a strip, not a panel: one line of status, the bridge under
        // it in small type, and controls no taller than a finger needs — the screen below is
        // what the app is for.
        return HStack(spacing: compact ? 8 : 16) {
            VStack(alignment: .leading, spacing: compact ? 0 : 2) {
                Group {
                    if offline {
                        Text("НЕТ СВЯЗИ С МОСТОМ")
                    } else if !c.state.connected {
                        Text("Мост не подключён к прибору")
                    } else {
                        Text("● \(c.state.model ?? "DPS-150") \(c.state.fw ?? "")")
                    }
                }
                .font(compact ? .subheadline.bold() : .title2.bold())
                .lineLimit(compact ? 1 : 2).minimumScaleFactor(0.6)
                .foregroundStyle(offline ? .white : c.state.connected ? cOK : cV)
                if offline, let why = app.linkError {
                    // the system's own words for why: selectable, to be copied into a report
                    Text(why).font(compact ? .caption2 : .caption).foregroundStyle(.white)
                        .lineLimit(compact ? 2 : 3).textSelection(.enabled)
                }
                // Which bridge, and adding one, live in Settings: here only what changes what
                // the screen can do. A phone shows the line only when control is refused.
                if !compact || (!offline && c.role == "view") {
                    Text(app.name(app.current) + (!offline && c.role == "view" ? " · " + L("только просмотр") : ""))
                        .font(compact ? .caption : .callout).lineLimit(1)
                        .foregroundStyle(offline ? .white : cDim)
                }
            }
            Spacer()
            Button { settings = true } label: {
                Image(systemName: "gearshape.fill").font(compact ? .title3 : .title)
                    .frame(width: compact ? 36 : 64, height: compact ? 44 : 64)
            }
            .tint(offline ? .white : cDim)
            .accessibilityLabel(L("Настройки"))
            Button { app.run { await $0.estop() } } label: {
                // 44 pt is the smallest height a finger hits reliably; STOP does not go below it.
                Text("СТОП").font(.system(size: compact ? 19 : 32, weight: .heavy)).foregroundStyle(.white)
                    .frame(width: compact ? 82 : 150, height: compact ? 44 : 88)
                    .background(cStop, in: RoundedRectangle(cornerRadius: compact ? 12 : 18))
                    .overlay(RoundedRectangle(cornerRadius: compact ? 12 : 18).stroke(.white, lineWidth: compact ? 2 : 3))
            }
            .accessibilityHint(L("Аварийно выключает выход"))
        }
        .padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 3 : 10)
        .background(offline ? cBad : Color.black)
        // While there is no link, ask every few seconds why; the task restarts when the
        // bridge on the screen or the link changes, and a link clears the reason.
        .task(id: "\(app.current) \(offline)") {
            app.forgetLinkError()   // whatever was shown belonged to the bridge or the attempt before
            while !Task.isCancelled {
                await app.probeLink()
                if !offline { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

extension RootView {
    /// One line about a bridge for the switcher: what it is doing right now.
    static func summary(_ b: BridgeClient) -> String {
        if b.link != .online { return L("нет связи") }
        if !b.state.connected { return L("нет прибора") }
        let now = b.state.output ? "\(fmt(b.tm?.v, 2)) \(L("В")) \(fmt(b.tm?.i, 3)) \(L("А"))" : L("выход выключен")
        return b.program.state == "running" ? L("заряд") + " " + now : now
    }
}

struct AlarmView: View {
    let text: String
    let ok: Bool
    let dismiss: () -> Void
    @State private var flash = false

    var body: some View {
        ZStack {
            (ok ? cGo : cBad).opacity(ok || flash ? 1 : 0.55).ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").font(.system(size: 120))
                Text(text).font(.system(size: 44, weight: .bold)).multilineTextAlignment(.center)
                    .minimumScaleFactor(0.5)
                Text("Нажмите, чтобы закрыть").font(.title2)
            }
            .foregroundStyle(.white).padding(40)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: dismiss)
        .onAppear { withAnimation(.easeInOut(duration: 0.4).repeatForever()) { flash = true } }
        .accessibilityAddTraits(.isButton)
    }
}

struct SettingsView: View {
    @Bindable var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Мост") {
                    if app.clients.count > 1 {
                        Picker(L("Мост"), selection: $app.current) {
                            ForEach(Array(app.clients.enumerated()), id: \.offset) { i, b in Text(app.name(i) + " · " + RootView.summary(b)).tag(i) }
                        }
                    }
                    LabeledContent("Имя") {
                        TextField(app.client.bridgeName.isEmpty ? L("Имя") : app.client.bridgeName,
                                  text: Binding(get: { app.address?.name ?? "" }, set: { app.rename($0) }))
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Адрес", value: app.address.map { "\($0.host):\($0.port)" } ?? "—")
                    LabeledContent("Доступ", value: app.client.role == "control" ? L("управление") : L("только просмотр"))
                    Button { app.adding = true; dismiss() } label: { Label("Добавить мост", systemImage: "plus") }
                    Button("Забыть мост", role: .destructive) {
                        app.forget()
                        dismiss()
                    }
                }
                Section {
                    Toggle("Не гасить экран, пока есть связь", isOn: $app.keepAwake)
                }
            }
            .navigationTitle("Настройки")
            .toolbar { Button("Готово") { dismiss() } }
        }
    }
}

// ---- console -------------------------------------------------------------

struct ConsoleView: View {
    let app: AppState
    @State private var presetsSheet = false
    @Environment(\.horizontalSizeClass) private var hsc
    @Environment(\.verticalSizeClass) private var vsc

    private var compact: Bool { hsc == .compact || vsc == .compact }
    private var c: BridgeClient { app.client }
    private var s: BridgeState { c.state }
    private var live: Bool { c.link == .online && s.connected }
    private var vMax: Double { min(s.limitV ?? 30, s.vmaxDev.flatMap { $0 > 0 ? $0 : nil } ?? 30) }
    private var iMax: Double { min(s.limitI ?? 5.1, s.imaxDev.flatMap { $0 > 0 ? $0 : nil } ?? 5.1) }

    var body: some View {
        GeometryReader { g in
            if compact {
                // phone: no scrolling — the presets are behind a button, the readouts take what is left
                if g.size.width > g.size.height {
                    HStack(alignment: .top, spacing: 10) {
                        meter.frame(width: g.size.width * 0.4)
                        controls(presetColumns: 0, inline: true)
                    }
                    .padding(10)
                } else {
                    VStack(spacing: 10) {
                        meter
                        controls(presetColumns: 0).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                    }
                    .padding(10)
                }
            } else if g.size.width > g.size.height {
                HStack(alignment: .top, spacing: 16) {
                    meter.frame(width: g.size.width * 0.46)
                    VStack(spacing: 0) {
                        controls(presetColumns: 3)
                        Spacer(minLength: 0)
                    }
                }
                .padding(16)
            } else {
                // the controls keep their size, the readouts take (and scale to) what is left
                VStack(spacing: 12) {
                    meter
                    controls(presetColumns: 6).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                }
                .padding(16)
            }
        }
        .background(Color.black)
    }

    private func readout(_ v: Double?, _ dec: Int, _ unit: String, _ color: Color, _ size: CGFloat) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 10) {
            Spacer(minLength: 0)
            Text(fmt(live ? v : nil, dec))
                .font(.system(size: size, weight: .semibold, design: .monospaced))
                .minimumScaleFactor(0.3).lineLimit(1)
            Text(unit).font(.system(size: size * 0.4, weight: .medium))
        }
        .foregroundStyle(live ? color : cDim)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: size * 1.25)
        .background(cPanel, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityElement(children: .combine)
    }

    private func chip(_ text: String, _ bg: Color, _ fg: Color = Color(hex: 0x101010)) -> some View {
        Text(text).font(compact ? .subheadline.bold() : .title3.bold()).foregroundStyle(fg)
            .lineLimit(1).minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, minHeight: compact ? 28 : 40)
            .background(bg, in: Capsule())
    }

    private var meter: some View {
        let tm = c.tm
        return VStack(spacing: compact ? 6 : 10) {
            readout(tm?.v, 3, "V", cV, compact ? 60 : 130)
            readout(tm?.i, 3, "A", cI, compact ? 60 : 130)
            readout(tm?.p, 2, "W", cP, compact ? 32 : 64)
            HStack(spacing: 8) {
                if live && s.output { chip("ON", cOK) } else { chip("OFF", cOff, cDim) }
                if live, let mode = tm?.mode {
                    if s.output { chip(mode, mode == "CC" ? cI : cV) } else { chip(mode, cOff, cDim) }
                } else {
                    chip("—", cOff, cDim)
                }
                switch live ? s.protection : nil {
                case nil: chip("—", cOff, cDim)
                case "": chip(L("защиты OK"), Color(hex: 0x24402e), cOK)
                case let p?: chip("⚠ \(p)", cBad, .white)
                }
            }
            HStack {
                Text(L("Вход %@ В", fmt(tm?.vin, 1)))
                Spacer()
                Text("\(fmt(tm?.temp, 0)) °C")
                Spacer()
                Text(L("%@ мА·ч", fmt(tm?.ah.map { $0 * 1000 }, 0)))
                Spacer()
                Text(L("%@ Вт·ч", fmt(tm?.wh, 2)))
            }
            .font(.system(size: compact ? 13 : 18, design: .monospaced)).foregroundStyle(cDim)
            .lineLimit(1).minimumScaleFactor(0.6)
        }
    }

    /// presetColumns 0 — a button that opens the presets; inline — one-row setpoints (a phone on its side).
    private func controls(presetColumns: Int, inline: Bool = false) -> some View {
        VStack(spacing: compact ? 8 : 12) {
            OutputButton(app: app, compact: compact, short: inline)
            if c.program.state == "running" {
                VStack(spacing: 10) {
                    Text(c.program.msg).font(.title3).frame(maxWidth: .infinity, alignment: .leading)
                    Button { app.run { await $0.stopProgram() } } label: {
                        Text("■ Остановить заряд").font(.title2.bold()).frame(maxWidth: .infinity, minHeight: 64)
                    }
                    .buttonStyle(.borderedProminent).tint(cStop)
                }
                .padding(14).background(cPanel, in: RoundedRectangle(cornerRadius: 18))
            } else {
                Setpoint(app: app, compact: compact, inline: inline, title: L("Напряжение"), unit: L("В"),
                         value: s.vset, hi: vMax, dec: 2, steps: [0.01, 0.1, 1], color: cV) { await $0.set(v: $1) }
                Setpoint(app: app, compact: compact, inline: inline, title: L("Ток"), unit: L("А"),
                         value: s.iset, hi: iMax, dec: 3, steps: [0.001, 0.01, 0.1], color: cI) { await $0.set(i: $1) }
                if presetColumns > 0 {
                    PresetGrid(app: app, columns: presetColumns, cell: 64)
                } else {
                    Button { presetsSheet = true } label: {
                        Label("Пресеты", systemImage: "square.grid.3x2.fill").font(.headline)
                            .frame(maxWidth: .infinity, minHeight: inline ? 40 : 48)
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.roundedRectangle(radius: 14)).tint(cDim)
                    .sheet(isPresented: $presetsSheet) {
                        VStack(spacing: 14) {
                            Text("Пресеты").font(.title2.bold())
                            PresetGrid(app: app, columns: 2, cell: 76) { presetsSheet = false }
                            Text("Нажмите — применить, удерживайте — изменить").font(.callout).foregroundStyle(cDim)
                        }
                        .padding(20)
                        .presentationDetents([.medium, .large])
                    }
                }
            }
        }
        .disabled(!live)
        .opacity(live ? 1 : 0.5)
    }
}

/// M1…M6. Tap — apply (then `applied`, e.g. to close the sheet); hold — the edit menu:
/// save the current setpoints into the preset or type its voltage / current.
struct PresetGrid: View {
    let app: AppState
    let columns: Int
    let cell: CGFloat
    var applied: () -> Void = {}

    private struct Edit: Identifiable {
        let n: Int
        let current: Bool   // which value the keypad edits
        var id: Int { n * 2 + (current ? 1 : 0) }
    }

    @State private var menu: Int?
    @State private var edit: Edit?

    private var s: BridgeState { app.client.state }
    private func preset(_ n: Int) -> [Double]? { s.presets.count >= n ? s.presets[n - 1] : nil }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            ForEach(1...6, id: \.self) { n in
                VStack(spacing: 2) {
                    Text("M\(n)").font(.title3.bold())
                    Text(preset(n).map { String(format: "%.2fV %.2fA", $0[0], $0[1]) } ?? "—")
                        .font(.system(size: 15, design: .monospaced)).foregroundStyle(cDim)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                .frame(maxWidth: .infinity, minHeight: cell)
                .background(cOff, in: RoundedRectangle(cornerRadius: 14))
                .contentShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture {
                    app.run { await $0.applyPreset(n) }
                    applied()
                }
                .onLongPressGesture(minimumDuration: 0.5) { menu = n }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(L("Нажмите — применить, удерживайте — изменить"))
                .accessibilityAction(named: Text("Изменить")) { menu = n }
            }
        }
        .confirmationDialog(menu.map { n in "M\(n): " + L("%@ В / %@ А", fmt(preset(n)?[0], 2), fmt(preset(n)?[1], 3)) } ?? "",
                            isPresented: Binding(get: { menu != nil }, set: { if !$0 { menu = nil } }),
                            titleVisibility: .visible, presenting: menu) { n in
            Button(L("Записать текущие уставки: %@ В / %@ А", fmt(s.vset, 2), fmt(s.iset, 3))) {
                if let v = s.vset, let i = s.iset { app.run { await $0.savePreset(n, v: v, i: i) } }
            }
            Button("Изменить напряжение…") { edit = Edit(n: n, current: false) }
            Button("Изменить ток…") { edit = Edit(n: n, current: true) }
        }
        .sheet(item: $edit) { e in
            Keypad(title: "M\(e.n) · " + (e.current ? L("Ток") : L("Напряжение")), unit: e.current ? L("А") : L("В"),
                   hi: e.current ? 5.1 : 30) { x in
                guard let p = preset(e.n) else { return }
                app.run { await $0.savePreset(e.n, v: e.current ? p[0] : x, i: e.current ? x : p[1]) }
            }
        }
    }
}

/// On: hold for 0.6 s (no accidental touches). Off: a single tap.
struct OutputButton: View {
    let app: AppState
    var compact = false
    var short = false   // a phone on its side
    @State private var pressing = false
    @State private var confirm = false

    private var on: Bool { app.client.state.output }

    /// Holding the button for its whole bar is the confirmation: a second question after it
    /// asked the same thing twice. Only a switch-on without a hold (VoiceOver's action) is
    /// still asked, when the bridge wants it for a high voltage.
    private func turnOn(confirmed: Bool) {
        Task {
            let a = await app.client.output(true, confirm: confirmed)
            if a.err == "need_confirm" { confirm = true } else if !a.ok { app.show(AppState.text(a)) }
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(on ? "ВЫХОД ВКЛ" : "ВЫХОД ВЫКЛ").font(.system(size: compact ? 26 : 34, weight: .heavy))
            Text(on ? "нажмите" : "удерживайте").font(compact ? .subheadline : .title3)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, minHeight: short ? 60 : compact ? 80 : 116)
        .background(alignment: .leading) {
            GeometryReader { g in
                Rectangle().fill(.white.opacity(0.3))
                    .frame(width: pressing ? g.size.width : 0)
                    .animation(pressing ? .linear(duration: 0.6) : .easeOut(duration: 0.15), value: pressing)
            }
        }
        .background(on ? cStop : cGo)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .onTapGesture { if on { app.run { await $0.output(false) } } }
        .onLongPressGesture(minimumDuration: 0.6, perform: { if !on { turnOn(confirmed: true) } },
                            onPressingChanged: { pressing = $0 && !on })
        .confirmationDialog(L("Включить выход при %@ В?", fmt(app.client.state.vset, 2)), isPresented: $confirm,
                            titleVisibility: .visible) {
            Button("Включить") { turnOn(confirmed: true) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { on ? app.run { await $0.output(false) } : turnOn(confirmed: false) }
    }
}

/// A setpoint: ± buttons send at once, a tap on the number opens the keypad.
struct Setpoint: View {
    let app: AppState
    var compact = false
    var inline = false   // one row: the value, then the ± buttons
    let title: String
    let unit: String
    let value: Double?
    let hi: Double
    let dec: Int
    let steps: [Double]
    let color: Color
    let send: @MainActor (BridgeClient, Double) async -> Ack

    /// What we asked for and the bridge has not confirmed yet: fast taps add up from it,
    /// not from the stale state.
    @State private var pending: Double?
    @State private var settle: Task<Void, Never>?
    @State private var keypad = false

    private func commit(_ target: Double) {
        let k = pow(10, Double(dec))
        let t = (min(max(target, 0), hi) * k).rounded() / k
        pending = t
        settle?.cancel()
        settle = Task {
            let a = await send(app.client, t)
            if !a.ok { app.show(AppState.text(a)) }
            if a.ok { try? await Task.sleep(for: .seconds(1.5)) }   // time for the state to come back
            if !Task.isCancelled { pending = nil }
        }
    }

    private func label(_ d: Double) -> String { (d > 0 ? "+" : "−") + String(format: "%g", abs(d)) }

    private var number: some View {
        Button { keypad = true } label: {
            Text(fmt(pending ?? value, dec) + " " + unit)
                .font(.system(size: inline ? 24 : compact ? 32 : 44, weight: .semibold, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(color).frame(minHeight: compact ? 44 : 60)
        }
        .accessibilityLabel(title)
        .accessibilityValue(fmt(pending ?? value, dec) + " " + unit)
    }

    private var bumps: some View {
        HStack(spacing: compact ? 4 : 8) {
            ForEach(steps.reversed().map { -$0 } + steps, id: \.self) { d in
                // own background instead of .bordered: its padding does not leave room for "+0.001" on a phone
                Button { if let base = pending ?? value { commit(base + d) } } label: {
                    Text(label(d)).font((compact ? Font.callout : .title2).weight(.semibold).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.5)
                        .padding(.horizontal, 2)
                        .frame(maxWidth: .infinity, minHeight: inline ? 44 : compact ? 48 : 60)
                        .background(color.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain).foregroundStyle(color)
                .accessibilityLabel(title + " " + label(d))
            }
        }
    }

    var body: some View {
        Group {
            if inline {
                HStack(spacing: 8) {
                    number.frame(width: 108, alignment: .trailing)
                    bumps
                }
            } else {
                VStack(spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(title).font(compact ? .body : .title3).foregroundStyle(cDim)
                        Spacer()
                        number
                    }
                    bumps
                }
            }
        }
        .padding(inline ? 6 : compact ? 10 : 14)
        .background(cPanel, in: RoundedRectangle(cornerRadius: 18))
        .sheet(isPresented: $keypad) {
            Keypad(title: title, unit: unit, hi: hi) { commit($0) }
        }
    }
}

/// Own numeric keypad: big keys, no system keyboard covering half the screen.
struct Keypad: View {
    let title: String
    let unit: String
    let hi: Double
    let apply: (Double) -> Void
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    private var number: Double? { Double(text).flatMap { (0...hi).contains($0) ? $0 : nil } }

    private func key(_ k: String) {
        switch k {
        case "⌫": if !text.isEmpty { text.removeLast() }
        case ".": if !text.contains(".") { text += text.isEmpty ? "0." : "." }
        default: if text.count < 7 { text += k }
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            Text(title + L(", до %@ %@", fmt(hi, 2), unit)).font(.title3).foregroundStyle(cDim)
            Text((text.isEmpty ? "—" : text) + " " + unit)
                .font(.system(size: 56, weight: .semibold, design: .monospaced))
                .foregroundStyle(text.isEmpty || number != nil ? Color.primary : cBad)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(["7", "8", "9", "4", "5", "6", "1", "2", "3", ".", "0", "⌫"], id: \.self) { k in
                    Button { key(k) } label: {
                        Text(k).font(.system(size: 34, weight: .medium)).frame(maxWidth: .infinity, minHeight: 72)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(k == "⌫" ? L("Стереть") : k)
                }
            }
            HStack(spacing: 10) {
                Button { dismiss() } label: { Text("Отмена").font(.title2).frame(maxWidth: .infinity, minHeight: 64) }
                    .buttonStyle(.bordered)
                Button {
                    if let number { apply(number) }
                    dismiss()
                } label: { Text("Применить").font(.title2.bold()).frame(maxWidth: .infinity, minHeight: 64) }
                    .buttonStyle(.borderedProminent)
                    .disabled(number == nil)
            }
        }
        .padding(24)
        .frame(maxWidth: 460)
        .presentationDetents([.height(640), .large])
    }
}

// ---- plot ----------------------------------------------------------------

struct CSVFile: Transferable {
    let rows: [Telemetry]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { f in
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let text = f.rows.reduce(into: "timestamp,voltage_v,current_a,power_w,mode,vin_v,temp_c,capacity_ah,energy_wh\n") {
                $0 += String(format: "%@,%.4f,%.4f,%.4f,%@,%.2f,%.1f,%.5f,%.5f\n",
                             iso.string(from: Date(timeIntervalSince1970: $1.ts / 1000)), $1.v, $1.i, $1.p,
                             $1.mode ?? "", $1.vin ?? 0, $1.temp ?? 0, $1.ah ?? 0, $1.wh ?? 0)
            }
            return Data(text.utf8)
        }
        .suggestedFileName("dps150.csv")
    }
}

struct PlotView: View {
    let app: AppState
    @State private var window = 300.0
    @State private var frozen: [Telemetry]?   // the snapshot shown while paused
    @Environment(\.horizontalSizeClass) private var hsc

    private static let windows: [(String, Double)] = [
        ("30 с", 30), ("1 мин", 60), ("5 мин", 300), ("15 мин", 900), ("1 ч", 3600), ("Всё", 0),
    ]

    // ponytail: decimation with a plain step down to ~600 points — narrow spikes may drop
    // out of the picture (they are in the CSV). If needed — min/max per bucket.
    private var points: [Telemetry] {
        let all = frozen ?? app.client.history
        guard let last = all.last else { return [] }
        let slice = window > 0 ? all.drop { $0.ts < last.ts - window * 1000 } : all[...]
        let step = max(1, slice.count / 600)
        return stride(from: slice.startIndex, to: slice.endIndex, by: step).map { slice[$0] }
    }

    private func chart(_ pts: [Telemetry], _ kp: KeyPath<Telemetry, Double>, _ color: Color, _ unit: String) -> some View {
        // an explicit range: a flat line (output off) would otherwise get no scale at all
        let ys = pts.map { $0[keyPath: kp] }
        let lo = ys.min() ?? 0, hi = ys.max() ?? 0, pad = max((hi - lo) * 0.1, 0.05)
        return Chart(pts, id: \.ts) {
            LineMark(x: .value("t", Date(timeIntervalSince1970: $0.ts / 1000)), y: .value(unit, $0[keyPath: kp]))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2.5))
        }
        .chartYScale(domain: (lo - pad)...(hi + pad))
        .chartYAxisLabel(unit)
        .accessibilityLabel(unit)
    }

    var body: some View {
        let pts = points
        VStack(spacing: 12) {
            // a phone in portrait: the window picker gets its own row
            let bar = hsc == .compact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            bar {
                Picker("Окно", selection: $window) {
                    ForEach(Self.windows, id: \.1) { Text(LocalizedStringKey($0.0)).tag($0.1) }
                }
                .pickerStyle(.segmented)
                HStack(spacing: 12) {
                Button { frozen = frozen == nil ? app.client.history : nil } label: {
                    Label(frozen == nil ? "Пауза" : "Дальше", systemImage: frozen == nil ? "pause.fill" : "play.fill")
                        .frame(minWidth: 110, maxWidth: hsc == .compact ? .infinity : nil, minHeight: hsc == .compact ? 44 : 60)
                }
                .buttonStyle(.bordered)
                ShareLink(item: CSVFile(rows: app.client.history), preview: SharePreview("dps150.csv")) {
                    Label("CSV", systemImage: "square.and.arrow.up")
                        .frame(minWidth: 90, maxWidth: hsc == .compact ? .infinity : nil, minHeight: hsc == .compact ? 44 : 60)
                }
                .buttonStyle(.bordered)
                }
            }
            if pts.isEmpty {
                ContentUnavailableView("Нет данных", systemImage: "chart.xyaxis.line")
            } else {
                chart(pts, \.v, cV, L("В"))
                chart(pts, \.i, cI, L("А"))
                chart(pts, \.p, cP, L("Вт"))
            }
        }
        .padding(16)
        .background(Color.black)
    }
}
