// SPDX-License-Identifier: GPL-3.0-or-later
// DPS-150 client: a reader thread plus a serial write queue with a 50 ms pause
// between frames (as the vendor software does).
// onFrame / onError are NOT called on the main thread.
import Foundation
import os

public struct SerialError: LocalizedError {
    public let errorDescription: String?
}

/// Standard macOS localization: the key is the Russian string, the translation
/// lives in Resources/en.lproj/Localizable.strings (build_app.sh puts it into the bundle).
public func L(_ key: String, _ args: CVarArg...) -> String {
    let f = NSLocalizedString(key, comment: "")
    return args.isEmpty ? f : String(format: f, arguments: args)
}

public func monotonic() -> Double { ProcessInfo.processInfo.systemUptime }

private func errnoText() -> String { String(cString: strerror(errno)) }

/// /dev/cu.* (not tty.*: those block on open), usbmodem first.
// ponytail: the device is guessed by the "usbmodem" name, without checking VID:PID 2E3C:5740.
// If other usbmodem devices get in the way, add an IOKit lookup.
public func findPorts() -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
    return names.filter { $0.hasPrefix("cu.") }.map { "/dev/" + $0 }
        .sorted { ($0.contains("usbmodem") ? "0" : "1") + $0 < ($1.contains("usbmodem") ? "0" : "1") + $1 }
}

public final class Device {
    public static let writeGap = 0.05

    private let fd: Int32
    private var isOpen = true
    private let onFrame: (Frame) -> Void
    private let onError: (String) -> Void
    private let txq = DispatchQueue(label: "dps150.tx")
    private let reader = DispatchGroup()
    private let st = OSAllocatedUnfairLock(initialState: (stopped: false, lastRx: monotonic(), txGen: 0))

    /// Time of the last received byte (monotonic); before the first one — the open time.
    public var lastRx: Double { st.withLock { $0.lastRx } }
    private var stopped: Bool { st.withLock { $0.stopped } }

    public convenience init(port: String, panelFree: Bool = false, onFrame: @escaping (Frame) -> Void,
                            onError: @escaping (String) -> Void) throws {
        let fd = open(port, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw SerialError(errorDescription: errnoText()) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var t = termios()
        tcgetattr(fd, &t)
        cfmakeraw(&t)
        cfsetspeed(&t, speed_t(B115200))
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        // read() returns 0 on the 100 ms timeout — so that the thread can finish
        withUnsafeMutableBytes(of: &t.c_cc) { $0[Int(VMIN)] = 0; $0[Int(VTIME)] = 1 }
        guard tcsetattr(fd, TCSANOW, &t) == 0 else {
            let msg = errnoText()
            Darwin.close(fd)
            throw SerialError(errorDescription: msg)
        }
        tcflush(fd, TCIOFLUSH)
        self.init(fd: fd, panelFree: panelFree, onFrame: onFrame, onError: onError)
    }

    /// An already open descriptor (the emulator socket). Device takes ownership and closes it.
    public init(fd: Int32, panelFree: Bool = false, onFrame: @escaping (Frame) -> Void,
                onError: @escaping (String) -> Void) {
        // For a socket this is what VTIME is for a tty: read() releases the thread every 100 ms (EAGAIN).
        // On a tty the call fails harmlessly with ENOTSOCK.
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        self.fd = fd
        self.onFrame = onFrame
        self.onError = onError
        pulseFlag.withLock { $0 = panelFree }

        DispatchQueue.global().async(group: reader) { [self] in readLoop() }
        // An open session locks the device's screen, buttons and knob. Without one the device
        // does not answer at all (tried with DPS_NO_SESSION=1 on 2026-12-11: "no data from
        // device"), so the session cannot simply be left out.
        //
        // With `panelFree` the session is opened only around each exchange and closed again,
        // so the front panel is the user's for most of every two seconds. Tried on a real unit
        // on 2026-12-11: it answers, the buttons and the knob work, and the lock on its screen
        // blinks with every exchange. The price is the readings: the device sends its 2 Hz
        // telemetry only into an open session, so they arrive with the dump, every two seconds.
        if pulse {
            exchange([frameBaud()] + [Reg.modelName, Reg.hardwareVersion, Reg.firmwareVersion, Reg.all].map(frameGet))
        } else {
            send(frameSession(true))
            send(frameBaud())
            for reg in [Reg.modelName, Reg.hardwareVersion, Reg.firmwareVersion] { send(frameGet(reg)) }
            refresh()
        }
    }

    private let pulseFlag = OSAllocatedUnfairLock(initialState: false)
    private var pulse: Bool { pulseFlag.withLock { $0 } }

    /// Switches between a standing session (the panel locked, telemetry at 2 Hz) and a session
    /// per exchange (the panel free), on a device that is already open.
    public func setPanelFree(_ on: Bool) {
        let changed = pulseFlag.withLock { free -> Bool in
            defer { free = on }
            return free != on
        }
        guard changed else { return }
        // What is in force until now is the other kind: close the standing session, or open
        // one. Queued behind whatever is still to be sent, so no exchange is cut in half.
        send(frameSession(!on))
        if !on { send(frameGet(Reg.all)) }
    }

    /// Frames that belong together. Pulsing, they get a session of their own, held open for a
    /// quarter of a second after the last one so that the answers arrive before it closes.
    private func exchange(_ frames: [[UInt8]]) {
        guard pulse else { return frames.forEach(send) }
        send(frameSession(true))
        frames.forEach(send)
        txq.async { Thread.sleep(forTimeInterval: 0.25) }
        send(frameSession(false))
    }

    /// Waits until everything queued has been sent (including "output off"),
    /// then closes the session and the port.
    // ponytail: no write timeout; if the device hangs and stops reading, close()
    // may hang. When the cable is pulled, write returns an error right away.
    public func close() {
        guard isOpen else { return }
        isOpen = false
        txq.sync {
            guard !stopped else { return }
            let f = frameSession(false)
            _ = write(fd, f, f.count)
            tcdrain(fd)
        }
        st.withLock { $0.stopped = true }
        _ = reader.wait(timeout: .now() + 1)
        Darwin.close(fd)
    }

    private func fail(_ msg: String) {
        let first = st.withLock { s -> Bool in
            defer { s.stopped = true }
            return !s.stopped
        }
        if first { onError(msg) }
    }

    private func readLoop() {
        let parser = FrameParser()
        var buf = [UInt8](repeating: 0, count: 256)
        while !stopped {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                fail(L("Ошибка чтения: %@", errnoText()))   // cable pulled out and the like
                return
            }
            if n == 0 { continue }
            st.withLock { $0.lastRx = monotonic() }
            parser.feed(Array(buf[..<n])).forEach(onFrame)
        }
    }

    // ---- commands ------------------------------------------------------------

    public func send(_ frame: [UInt8]) {
        let g = st.withLock { $0.txGen }
        txq.async { [self] in
            guard st.withLock({ !$0.stopped && $0.txGen == g }) else { return }   // dropped by estop()
            if write(fd, frame, frame.count) != frame.count {
                fail(L("Ошибка записи: %@", errnoText()))
                return
            }
            Thread.sleep(forTimeInterval: Self.writeGap)
        }
    }

    /// Emergency stop: drops everything still queued (an "output on" must not run after
    /// this) and switches the output off right now, bypassing the queue. Then once more
    /// through the queue, in case the device missed a frame that came inside the 50 ms gap.
    public func estop() {
        st.withLock { $0.txGen += 1 }
        let f = (pulse ? frameSession(true) : []) + frameSet(Reg.outputEnable, byte: 0)   // no session, no answer
        if !stopped { _ = write(fd, f, f.count) }
        setOutput(false)
    }

    public func refresh() { exchange([frameGet(Reg.all)]) }

    /// Writes a register and immediately requests a dump, as the vendor software does.
    public func set(_ reg: UInt8, _ value: Double) { exchange([frameSet(reg, float: value), frameGet(Reg.all)]) }
    public func set(_ reg: UInt8, byte: UInt8) { exchange([frameSet(reg, byte: byte), frameGet(Reg.all)]) }

    public func setVoltage(_ v: Double) { set(Reg.voltageSet, v) }
    public func setCurrent(_ a: Double) { set(Reg.currentSet, a) }
    public func setOutput(_ on: Bool) { set(Reg.outputEnable, byte: on ? 1 : 0) }
    public func setMetering(_ on: Bool) { set(Reg.meteringEnable, byte: on ? 1 : 0) }

    /// n = 1...6
    public func setPreset(_ n: Int, v: Double, a: Double) {
        let reg = Reg.groupBase + UInt8((n - 1) * 2)
        exchange([frameSet(reg, float: v), frameSet(reg + 1, float: a), frameGet(Reg.all)])
    }
}
