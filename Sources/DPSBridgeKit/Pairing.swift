// SPDX-License-Identifier: GPL-3.0-or-later
// The pairing secret of a power supply. A client that presents it gets the "control"
// role (see BRIDGE_API.md). It is made from the unit's USB serial number, so it belongs
// to the unit and not to the bridge: the Mac app from GitHub, the one from the App Store
// and a standalone bridge all hand out the same secret for the same DPS-150, and a client
// paired through one of them is paired with the others.
//
// What that costs: whoever has had the unit on a USB cable can work the secret out. The
// serial number is 48 bits, which nobody guesses over the network, and it is never sent
// to a client — nor is anything else made from it, so that it cannot be searched for.
import CryptoKit
import Foundation

public enum Pairing {
    /// 32 hex digits. The same on every bridge: a standalone one computes
    /// SHA-256("dps150-bridge-token-v1:" + serial) and takes the first 16 bytes.
    public static func token(serial: String) -> String {
        SHA256.hash(data: Data(("dps150-bridge-token-v1:" + serial).utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
