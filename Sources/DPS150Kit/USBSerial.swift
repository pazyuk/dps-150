// SPDX-License-Identifier: GPL-3.0-or-later
// The USB serial number of the device behind a serial port. The DPS-150 says nothing
// about itself over its own protocol that tells two units apart, but its USB descriptor
// carries a serial number, and that is what the pairing secret is made from: every
// bridge the same unit is plugged into then has the same secret (see Pairing).
import Foundation
#if os(macOS)
import IOKit
import IOKit.serial
#endif

/// nil for a port that is not a USB device, or whose device reports no serial number.
public func usbSerialNumber(ofPort path: String) -> String? {
    #if os(macOS)
    var iterator: io_iterator_t = 0
    if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS {
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let callout = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String, callout == path else { continue }
            // the USB device node is a parent of the serial service and carries the key
            if let serial = IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, "USB Serial Number" as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String, !serial.isEmpty {
                return serial
            }
        }
    }
    #endif
    return usbSerialNumber(fromPortName: path)
}

/// What the registry would have said, read off the port's name: macOS calls a USB modem
/// `cu.usbmodem<serial number><interface number>`. A fallback for when the registry cannot
/// be read (the App Store sandbox may refuse), so that the store build and the GitHub build
/// on one Mac still arrive at the same secret. A device without a serial number is named
/// after its place on the bus instead — a few digits — and that must not pass for one:
/// a secret made from it could be guessed.
public func usbSerialNumber(fromPortName path: String) -> String? {
    let name = (path as NSString).lastPathComponent
    guard name.hasPrefix("cu.usbmodem") else { return nil }
    let serial = name.dropFirst("cu.usbmodem".count).dropLast()   // the last character is the interface number
    return serial.count >= 10 ? String(serial) : nil
}
