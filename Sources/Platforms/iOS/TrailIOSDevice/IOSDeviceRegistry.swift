import TrailRuntime

/// A physical device the host can reach right now, USB and Wi-Fi merged under one UDID.
public struct IOSPresentDevice: Sendable, Hashable {
    public let udid: String
    /// Distinct transports in canonical order (USB first).
    public let transports: [DeviceTransport]
    /// Changes every time the device goes from absent to present, so a cache of what lockdown said
    /// is dropped when the phone is replugged or rebooted. A second transport does not change it.
    public let attachGeneration: UInt64
    /// The device's IP address on the network, from the direct discovery (never usbmuxd's); nil when it is not there.
    public let networkAddress: String?

    public init(udid: String, transports: [DeviceTransport], attachGeneration: UInt64, networkAddress: String? = nil) {
        self.udid = udid
        self.transports = transports.sorted()
        self.attachGeneration = attachGeneration
        self.networkAddress = networkAddress
    }

    public var activeTransport: DeviceTransport {
        transports.contains(.usb) ? .usb : .network
    }
}

/// In-memory picture of the devices the host reaches: USB from usbmuxd's attached devices, the network from the
/// direct discovery (heartbeat presence). usbmuxd's own Network entries are ignored: one path to a phone on Wi-Fi.
/// Detach events carry only the mux id, so the registry keeps every USB entry by mux id and derives the per-UDID view.
struct IOSDeviceRegistry: Sendable {
    private var entries: [Int: USBMuxdDevice] = [:]
    private var generations: [String: UInt64] = [:]
    private var lastGeneration: UInt64 = 0
    /// Phones whose heartbeat is alive, by UDID, with the IP they answer on.
    private var network: [String: String] = [:]
    /// USB devices currently in a brief expected re-enumeration grace (e.g. iOS 26 CMIO USB Config 4↔5):
    /// keeps `.usb` present until either the cable re-attaches or the grace expires.
    private var usbReenumerating: Set<String> = []

    /// A phone the direct discovery found alive (`address`) or lost (nil). Every appearance after a loss is a new
    /// attach (a new generation, as a replug), unless the cable keeps the phone attached throughout.
    mutating func setNetwork(udid: String, address: String?) {
        guard let address else {
            guard network.removeValue(forKey: udid) != nil else { return }
            if !hasUSB(udid) { generations.removeValue(forKey: udid) }
            return
        }
        if network[udid] == nil, !hasUSB(udid) {
            lastGeneration += 1
            generations[udid] = lastGeneration
        }
        network[udid] = address
    }

    /// Replaces the USB entries with a fresh `ListDevices` snapshot (its Network entries are ignored).
    mutating func replaceAll(with devices: [USBMuxdDevice]) {
        entries = Dictionary(devices.filter { $0.transport == .usb }.map { ($0.muxID, $0) }, uniquingKeysWith: { _, latest in latest })
        usbReenumerating.subtract(entries.values.map(\.udid))
        let present = Set(entries.values.map(\.udid)).union(usbReenumerating).union(network.keys)
        generations = generations.filter { present.contains($0.key) }
        for udid in present.sorted() where generations[udid] == nil {
            lastGeneration += 1
            generations[udid] = lastGeneration
        }
    }

    /// The UDID of the currently tracked USB entry with `muxID`, if any.
    func usbUDID(forMuxID muxID: Int) -> String? {
        entries[muxID]?.udid
    }

    /// Holds `.usb` presence for `udid` across an expected brief USB re-enumeration.
    mutating func beginUSBReenumeration(udid: String) {
        usbReenumerating.insert(udid)
        if generations[udid] == nil {
            lastGeneration += 1
            generations[udid] = lastGeneration
        }
    }

    /// Ends the re-enumeration grace for `udid` (grace expired without re-attach).
    mutating func endUSBReenumeration(udid: String) {
        guard usbReenumerating.remove(udid) != nil else { return }
        if !hasUSB(udid), network[udid] == nil {
            generations.removeValue(forKey: udid)
        }
    }

    /// Applies one attach, detach or pairing event.
    mutating func apply(_ event: USBMuxdEvent) {
        switch event {
        case let .attached(device):
            guard device.transport == .usb else { return }
            usbReenumerating.remove(device.udid)
            if generations[device.udid] == nil {
                lastGeneration += 1
                generations[device.udid] = lastGeneration
            }
            entries[device.muxID] = device
        case let .detached(muxID):
            guard let removed = entries.removeValue(forKey: muxID) else { return }
            if !hasUSB(removed.udid), network[removed.udid] == nil {
                generations.removeValue(forKey: removed.udid)
            }
        case let .paired(muxID):
            // The user tapped Trust: what lockdown answered for this plug (untrusted) is over. A new
            // generation makes every reader ask again, as a replug would, with no cable moved.
            guard let paired = entries[muxID] else { return }
            lastGeneration += 1
            generations[paired.udid] = lastGeneration
        }
    }

    /// usbmuxd is gone: its entries go; the network ones stay (they do not depend on it).
    mutating func clear() {
        entries = [:]
        usbReenumerating = []
        generations = generations.filter { network[$0.key] != nil }
    }

    private func hasUSB(_ udid: String) -> Bool {
        usbReenumerating.contains(udid) || entries.values.contains { $0.udid == udid }
    }

    func devices() -> [IOSPresentDevice] {
        let usb = Set(entries.values.map(\.udid)).union(usbReenumerating)
        return usb.union(network.keys).sorted().map { udid in
            IOSPresentDevice(
                udid: udid,
                transports: (usb.contains(udid) ? [.usb] : []) + (network[udid] != nil ? [.network] : []),
                attachGeneration: generations[udid] ?? 0,
                networkAddress: network[udid]
            )
        }
    }
}
