import Foundation
import IOKit
import IOKit.serial

/// A serial device plus the USB facts needed to tell the radio's two ports apart.
public struct SerialPortInfo: Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let vendorID: Int?
    public let productID: Int?
    public let usbSerial: String?
    public let locationID: Int?
    /// USB interface number. On the CP2105 bridge in the FTDX10, 0 = Enhanced (CAT), 1 = Standard (keying/PTT).
    public let interfaceNumber: Int?
    public let productName: String?

    public init(path: String, vendorID: Int? = nil, productID: Int? = nil, usbSerial: String? = nil,
                locationID: Int? = nil, interfaceNumber: Int? = nil, productName: String? = nil) {
        self.path = path; self.vendorID = vendorID; self.productID = productID; self.usbSerial = usbSerial
        self.locationID = locationID; self.interfaceNumber = interfaceNumber; self.productName = productName
    }

    public var displayName: String {
        let base = (path as NSString).lastPathComponent
        if let p = productName { return "\(base) — \(p)" }
        return base
    }

    /// Ports sharing a physical USB device.
    public func isSibling(of other: SerialPortInfo) -> Bool {
        guard path != other.path else { return false }
        if let a = usbSerial, let b = other.usbSerial, !a.isEmpty { return a == b }
        if let a = locationID, let b = other.locationID { return a == b }
        return false
    }
}

public enum SerialPortScanner {
    /// Silicon Labs CP2105 dual UART, used by the FTDX10 (and FT-991A, FTDX101, FT-710…).
    public static let cp2105 = (vendor: 0x10C4, product: 0xEA70)

    public static func list() -> [SerialPortInfo] {
        let matching = IOServiceMatching(kIOSerialBSDServiceValue) as NSMutableDictionary
        matching[kIOSerialBSDTypeKey] = kIOSerialBSDAllTypes
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return fallbackList()
        }
        defer { IOObjectRelease(iterator) }
        var result: [SerialPortInfo] = []
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            guard let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String else { continue }
            if path.hasSuffix("Bluetooth-Incoming-Port") || path.contains("debug-console") { continue }
            func search(_ key: String) -> AnyObject? {
                IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
            }
            result.append(SerialPortInfo(
                path: path,
                vendorID: (search("idVendor") as? NSNumber)?.intValue,
                productID: (search("idProduct") as? NSNumber)?.intValue,
                usbSerial: search("USB Serial Number") as? String ?? search("kUSBSerialNumberString") as? String,
                locationID: (search("locationID") as? NSNumber)?.intValue,
                interfaceNumber: (search("bInterfaceNumber") as? NSNumber)?.intValue,
                productName: search("USB Product Name") as? String ?? search("kUSBProductString") as? String
            ))
        }
        return result.sorted { $0.path < $1.path }
    }

    private static func fallbackList() -> [SerialPortInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { $0.hasPrefix("cu.") && !$0.contains("Bluetooth") }
            .sorted().map { SerialPortInfo(path: "/dev/" + $0) }
    }

    public static func isCP2105(_ p: SerialPortInfo) -> Bool {
        p.vendorID == cp2105.vendor && p.productID == cp2105.product
    }

    /// Ports that are safe to probe with "ID;" during automatic discovery: CP2105 interface 0 only.
    /// The Standard port (interface 1) is never opened during discovery, because opening a port can
    /// briefly raise DTR, and DTR may be wired to CW keying or PTT on that port.
    public static func catCandidates(_ ports: [SerialPortInfo]) -> [SerialPortInfo] {
        ports.filter { isCP2105($0) && $0.interfaceNumber == 0 }
    }

    /// The keying (Standard COM) port belonging to the same radio as `catPort`.
    public static func keyingPort(for catPort: SerialPortInfo, in ports: [SerialPortInfo]) -> SerialPortInfo? {
        ports.first { $0.isSibling(of: catPort) && $0.interfaceNumber == 1 }
            ?? ports.first { $0.isSibling(of: catPort) }
    }
}
