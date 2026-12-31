import Foundation
import Network
import Observation
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMedia
import TrailMirror
import UIKit

/// The app's state. Live, it talks to every paired Mac's daemon through the host base of
/// `TrailClient` (`HostDirectory` keeps the pairings, `HostedCatalog` keeps one connection per Mac
/// and the united device list); in DEBUG the States picker swaps in sample data (`apply(_:)`) so
/// every layout can be checked without a Mac.
@MainActor
@Observable
final class MobileStore {
    /// The paired Macs in the order the sidebar shows them, with where each connection stands.
    private(set) var hosts: [RemoteHost] = [] {
        // The last Mac went away (forgotten): pairing opens again.
        didSet { if !oldValue.isEmpty { openPairingWithoutMacs() } }
    }
    /// The first list of hosts arrived: until then the app does not know whether a Mac is paired.
    private(set) var hostsLoaded = false {
        didSet { openPairingWithoutMacs() }
    }
    /// Every Mac announcing Trail on this network (Bonjour), paired or not.
    var discoveredMacs: [RemoteMac] = []
    private(set) var nearbySearch: NearbySearch = .notStarted
    var pairing: PairingPhase = .searching
    /// The pairing sheet is open: asked for (Settings, the empty list, pairing again) or opened by
    /// itself with no Mac paired.
    var addingMac = false
    /// Settings is open (a sheet over the device list).
    var showsSettings = false

    /// Every device of every Mac, host by host in `hosts` order. Each change reaches the workspaces
    /// of the devices shown (`syncWorkspaces`).
    private(set) var devices: [RemoteDevice] = [] {
        didSet { syncWorkspaces() }
    }
    var selectedDeviceID: RemoteDevice.ID?

    /// Something the person asked for failed; the screen that asked shows it.
    var lastError: String?

    /// Devices shown in their own window (iPad, `DetachedDeviceWindow`), as Trail Desktop's
    /// "Open in Separate Window".
    var detachedDeviceIDs: Set<RemoteDevice.ID> = []

    #if DEBUG
    /// Sample data instead of a Mac (DEBUG States picker).
    private(set) var isSample = false
    #endif
    private let keychain: KeychainHostStore
    @ObservationIgnored private var usbIdentity: TrailMobileUSBIdentity?
    private let directory: HostDirectory
    private let catalog: HostedCatalog
    /// Each Mac's connection (its client, who controls its devices, the mirror's link), for its
    /// devices' operations and workspaces. Kept across catalog changes, so control stays put.
    @ObservationIgnored private var connections: [String: RemoteHostConnection] = [:]
    private var lastSnapshot: HostedCatalogSnapshot?
    private var catalogTask: Task<Void, Never>?
    private var renewalTasks: [String: Task<Void, Never>] = [:]
    private var pairingTask: Task<Void, Never>?
    private var pairingConfirmation: TrailRemotePairingConfirmation?
    private(set) var isNearbyPairing = false
    @ObservationIgnored private var nearbyAttempt: NearbyAttempt?
    @ObservationIgnored private var nearbyOpening = false
    @ObservationIgnored private var nearbySuspended = false
    @ObservationIgnored private var nearbyCloseFailure: PairingFailure?
    private var browser: MacBrowser?
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var networkMonitorID: UUID?
    @ObservationIgnored private var lastNetworkPath: NWPath?
    @ObservationIgnored private var rediscoveries: [String: (mac: RemoteMac, task: Task<Void, Never>)] = [:]
    private nonisolated static let log = TrailLogger(.app, "store")

    init() {
        // The single-Mac layout of the app before hosts moves over once, before the directory is
        // first read, so a Mac paired back then keeps working without pairing again.
        let keychain = KeychainHostStore()
        self.keychain = keychain
        do {
            if let migrated = try keychain.migrateLegacyRecord() {
                Self.log.notice("Paired computer migrated to the host list host=\(migrated.daemonID, privacy: .hash)")
            }
        } catch {
            Self.log.error("The paired computer could not be migrated: \(error: error)")
        }
        directory = HostDirectory(store: keychain)
        catalog = HostedCatalog(directory: directory, clientKind: .remote)
        #if DEBUG
        // Debug launch argument `-TrailMobileDevice <host>/<device>` opens on that device, for
        // captures (`HostedDeviceID.stringValue`).
        selectedDeviceID = UserDefaults.standard.string(forKey: "TrailMobileDevice").flatMap(HostedDeviceID.init(stringValue:))
        // `-TrailMobileScenario <name>` picks a state, `-TrailMobilePresent <name>` opens a screen
        // over it (`Presentation`); either alone is enough, for captures.
        let scenario = UserDefaults.standard.string(forKey: "TrailMobileScenario").flatMap(Scenario.init)
        let presentation = UserDefaults.standard.string(forKey: "TrailMobilePresent").flatMap(Presentation.init)
        if scenario != nil || presentation != nil {
            apply(scenario ?? .live)
            if let presentation { present(presentation) }
            return
        }
        #endif
        followCatalog()
        // Asked before (or already paired, which asked): browse at once.
        if UserDefaults.standard.bool(forKey: Self.localNetworkAskedKey) { startNearbySearch() }
    }

    deinit {
        networkMonitor?.cancel()
        for discovery in rediscoveries.values { discovery.task.cancel() }
    }

    private static let localNetworkAskedKey = "TrailRemoteLocalNetworkAsked"


    var selectedDevice: RemoteDevice? {
        devices.first { $0.id == selectedDeviceID }
    }

    func device(_ id: RemoteDevice.ID) -> RemoteDevice? {
        devices.first { $0.id == id }
    }

    /// The name of the Mac the device is on.
    func hostName(of device: RemoteDevice) -> String? {
        hosts.first { $0.id == device.id.hostID }?.name
    }

    /// The devices of one Mac, the available ones first.
    func devices(of host: RemoteHost) -> [RemoteDevice] {
        devices.filter { $0.id.hostID == host.id }
    }

    /// Pairing is one sheet over the list, for the first Mac and any other: the Macs to pair with,
    /// then each step of a pairing in place of them. It opens by itself when
    /// the app starts with no Mac or the last one is forgotten (`openPairingWithoutMacs`), and for
    /// a pairing link opened from outside; it closes like any sheet, and the empty list behind
    /// offers to connect a Mac.
    var showsPairingSheet: Bool {
        get {
            // An unreachable Mac can leave a cancellation unresolved. The sheet can close,
            // but adding a Mac again must return to that request before starting another.
            if case .failed(.nearbyUncertain) = pairing { return hostsLoaded && addingMac }
            return hostsLoaded && (addingMac || pairing.isInFlight)
        }
        set {
            guard !newValue else { return }
            dismissPairing()
        }
    }

    /// No Mac paired: the pairing sheet opens.
    private func openPairingWithoutMacs() {
        if hostsLoaded, hosts.isEmpty, !addingMac { addingMac = true }
    }

    // MARK: - Hosts

    /// Macs announcing Trail nearby that this device is not paired with.
    var nearbyUnpairedMacs: [RemoteMac] {
        var seen = Set(hosts.map(\.id))
        return discoveredMacs.filter { seen.insert($0.id).inserted }
    }

    /// Macs announcing Trail nearby that this device is paired with already: the end of the
    /// nearby list, so adding another Mac does not leave the person looking for the one they have.
    var nearbyPairedMacs: [RemoteMac] {
        hosts.compactMap(nearbyMac(for:))
    }

    /// The paired Mac announces Trail on this network now: it is awake and here, so a failing
    /// connection is Trail's, not the network's.
    func isOnNetwork(_ host: RemoteHost) -> Bool {
        nearbyMac(for: host) != nil
    }

    private func nearbyMac(for host: RemoteHost) -> RemoteMac? {
        #if DEBUG
        if isSample { return discoveredMacs.first { $0.id == host.id } }
        #endif
        guard let paired = lastSnapshot?.hosts.first(where: { $0.id == host.id })?.host else { return nil }
        return discoveredMacs.first { paired.matchesBonjour(id: $0.id, fingerprintPrefix: $0.fingerprintPrefix) }
    }

    /// No Mac is connected and at least one is being reached now (launch, Retry): the list waits
    /// for the answer instead of showing what it had.
    var isConnectingToHosts: Bool {
        !hosts.contains(where: \.isUp) && hosts.contains { if case .connecting = $0.state { true } else { false } }
    }

    /// Every paired Mac is out of reach: the list says so once, above all of them.
    var allHostsDown: Bool {
        !hosts.isEmpty && hosts.allSatisfy { if case .connecting = $0.state { false } else { !$0.isUp } }
    }

    /// Starts looking for Macs; the first time, iOS shows its Local Network alert now.
    func startNearbySearch() {
        #if DEBUG
        // Sample data never browses nor remembers that iOS asked: the next launch is not a real one.
        if isSample { nearbySearch = .searching; return }
        #endif
        UserDefaults.standard.set(true, forKey: Self.localNetworkAskedKey)
        if nearbySearch == .notStarted { nearbySearch = .searching }
        if let browser {
            browser.restart()
            return
        }
        let browser = MacBrowser { [weak self] macs in
            guard let self else { return }
            #if DEBUG
            if self.isSample { return }
            #endif
            self.discoveredMacs = macs
            self.discoverDisconnectedHosts()
        } onDenied: { [weak self] denied in
            guard let self else { return }
            #if DEBUG
            if self.isSample { return }
            #endif
            self.nearbySearch = denied ? .denied : .searching
        }
        self.browser = browser
        browser.start()
    }

    private func followNetworkPath() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let id = UUID()
        networkMonitorID = id
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.networkMonitorID == id else { return }
                let previous = self.lastNetworkPath
                self.lastNetworkPath = path
                guard let previous, previous != path else { return }
                // The old network's Browse results and pending resolutions are no longer current.
                self.browser?.restart()
                if path.status == .satisfied { await self.catalog.reconnectUnreachableHosts() }
            }
        }
        monitor.start(queue: .main)
    }

    private func discoverDisconnectedHosts() {
        let current = hosts.filter { !$0.isUp && !$0.state.isTerminal }
        for id in Array(rediscoveries.keys) {
            let nearby = current.first(where: { $0.id == id }).flatMap(nearbyMac(for:))
            if rediscoveries[id]?.mac != nearby { rediscoveries.removeValue(forKey: id)?.task.cancel() }
        }
        for host in current where rediscoveries[host.id] == nil {
            guard let mac = nearbyMac(for: host), let service = mac.endpoint else { continue }
            // Keep the attempt for this announcement until it changes, leaves, or the host
            // connects. Repeated unreachable catalog snapshots must not trigger a retry loop.
            let task = Task { [catalog] in
                await catalog.rediscover(id: host.id, fingerprintPrefix: mac.fingerprintPrefix, service: service)
            }
            rediscoveries[host.id] = (mac, task)
        }
    }

    /// Back in the app (maybe from Settings): a refused search tries again, so turning Local
    /// Network on shows the Macs without relaunching.
    func appBecameActive() {
        #if DEBUG
        if isSample { return }
        #endif
        guard nearbySearch == .denied else { return }
        startNearbySearch()
    }

    /// The app's page in Settings, where Local Network is turned on.
    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Tries the Mac again now, instead of waiting for the next automatic attempt.
    func reconnect(_ host: RemoteHost) {
        #if DEBUG
        if isSample {
            update(host: host.id) { $0.state = .connecting }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                self?.update(host: host.id) { $0.state = .connected(protocolVersion: .current) }
                self?.updateAllDevices { $0.hostState = .connected(protocolVersion: .current) }
            }
            return
        }
        #endif
        rediscoveries.removeValue(forKey: host.id)?.task.cancel()
        discoverDisconnectedHosts()
        Task { [catalog] in await catalog.reconnect(id: host.id) }
    }

    /// Tries the device's Mac again, from a notice that offers Retry (a failed workspace, a lost
    /// mirror, input that did not come up). With sample data nothing is retried.
    func retry(_ device: RemoteDevice) {
        #if DEBUG
        if isSample {
            Self.log.debug("Retry ignored with sample data device=\(device.id.stringValue, privacy: .hash)")
            return
        }
        #endif
        guard let host = hosts.first(where: { $0.id == device.id.hostID }) else { return }
        if !host.isUp {
            reconnect(host)
            return
        }
        // The Mac is up: only this device's mirror opens again, not the whole connection.
        Self.log.debug("Retry of the device's mirror, the computer is up device=\(device.id.stringValue, privacy: .hash)")
        workspace(for: device).showScreen()
    }

    /// The Mac forgot this device: pairing again (its QR) brings it back with a new identity.
    func pairAgain(_: RemoteHost) {
        addingMac = true
    }

    private func update(host id: String, _ change: (inout RemoteHost) -> Void) {
        guard let index = hosts.firstIndex(where: { $0.id == id }) else { return }
        change(&hosts[index])
    }

    private func updateAllDevices(_ change: (inout RemoteDevice) -> Void) {
        for index in devices.indices { change(&devices[index]) }
    }

    /// The Mac may ask over USB as soon as the catalog subscribes. Only a paired install
    /// answers, with the same key for every host.
    private func updateUSBIdentity(pairing: Bool = false) {
        do {
            if !pairing, try keychain.records().isEmpty {
                usbIdentity = nil
                return
            }
            guard usbIdentity == nil else { return }
            let spki = try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: DeviceKey.clientKey())
            usbIdentity = try TrailMobileUSBIdentity(subjectPublicKeyInfo: spki)
        } catch {
            Self.log.debug("USB identity unavailable: \(error: error)")
        }
    }

    /// Follows the united catalog: the Macs, their connections and their devices, as they change.
    private func followCatalog() {
        updateUSBIdentity()
        catalogTask?.cancel()
        catalogTask = Task { [weak self, catalog] in
            await catalog.start()
            for await snapshot in await catalog.changes() {
                guard let self else { return }
                apply(snapshot)
            }
        }
    }

    /// This device's own IP addresses, read when a catalog snapshot is applied.
    private var ownAddresses: Set<String> = []

    private func apply(_ snapshot: HostedCatalogSnapshot) {
        let previous = lastSnapshot
        lastSnapshot = snapshot
        ownAddresses = LocalAddresses.current()
        hosts = snapshot.hosts.filter { !forgettingHostIDs.contains($0.id) }
            .map { RemoteHost(id: $0.id, name: $0.host.name, state: $0.state) }
        // After the hosts: loaded with the list still empty would open pairing on every launch.
        hostsLoaded = true
        if !hosts.isEmpty {
            // Paired installs need discovery even if the pairing sheet was never opened on this run.
            if browser == nil { startNearbySearch() }
            followNetworkPath()
        }
        discoverDisconnectedHosts()
        // Devices first: a forgotten Mac's devices leave the list, and their workspaces with them.
        rebuildDevices()
        updateConnections(snapshot)
        for entry in snapshot.hosts {
            let wasConnected = previous?.hosts.first { $0.id == entry.id }?.state.isConnected ?? false
            if entry.state.isConnected, !wasConnected, let client = entry.client {
                renewCertificateIfDue(hostID: entry.id, using: client)
            }
        }
        for id in renewalTasks.keys where !snapshot.hosts.contains(where: { $0.id == id }) {
            renewalTasks.removeValue(forKey: id)?.cancel()
        }
    }

    /// The device list as the catalog last said it, in the sidebar's order; also the way back from
    /// an optimistic change (`perform`) that the Mac did not confirm.
    private func rebuildDevices() {
        guard let snapshot = lastSnapshot else { return }
        var result: [RemoteDevice] = []
        for entry in snapshot.hosts {
            let own = snapshot.devices
                .filter { $0.id.hostID == entry.id }
                // Older Macs send the complete list. Keep the address check for those connections.
                .filter { !Self.isThisDevice($0.descriptor, ownAddresses: ownAddresses) }
                .sorted { DeviceListOrder.areInOrder(Self.orderKey($0.descriptor), Self.orderKey($1.descriptor)) }
                .map(Self.device(from:))
            // Within a Mac the Desktop sidebar's bands: the devices this Trail is on, then the
            // ones free to use, the ones off, the unavailable; the daemon's order inside each.
            result += Self.banded(own)
        }
        devices = result
        resolveAwaitingReady()
        // Never picks a device by itself: on iPhone a selection opens it. One that went away
        // is let go.
        if let selectedDeviceID, !devices.contains(where: { $0.id == selectedDeviceID }) {
            self.selectedDeviceID = nil
        }
    }

    static func isThisDevice(_ descriptor: DeviceDescriptor, ownAddresses: Set<String>) -> Bool {
        guard descriptor.platform == .ios, descriptor.environment == .physical,
              let address = descriptor.physicalConnection?.networkAddress
        else { return false }
        return ownAddresses.contains(address)
    }

    /// The Desktop sidebar's order (`DeviceDisplayState.listTier`), stable inside each band.
    static func banded(_ devices: [RemoteDevice]) -> [RemoteDevice] {
        devices.enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element.displayState.listTier(isAvailable: lhs.element.isAvailable)
                let right = rhs.element.displayState.listTier(isAvailable: rhs.element.isAvailable)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    // MARK: - Device workspaces

    /// One workspace per device a view has shown (`MobileDeviceWorkspace`), kept while the device
    /// is listed. Made on first read from a view body, so not observed; `workspaceRevision` tells
    /// the views when one was replaced or dropped.
    @ObservationIgnored private var workspaces: [RemoteDevice.ID: MobileDeviceWorkspace] = [:]
    private(set) var workspaceRevision = 0
    @ObservationIgnored private var streamPauseBackgroundTask = UIBackgroundTaskIdentifier.invalid
    /// Each device's real shell, kept so a known device shows it at once.
    @ObservationIgnored private let frameLibrary = DeviceFrameLibrary.persistent(appFolder: "TrailRemote")
    /// Each foldable's 3D model, from the Mac (the source of truth) and kept by sha256.
    @ObservationIgnored private let modelLibrary = DeviceModelLibrary.persistent(appFolder: "TrailRemote")

    /// The device's workspace, made the first time a view asks for it.
    func workspace(for device: RemoteDevice) -> MobileDeviceWorkspace {
        _ = workspaceRevision
        if let existing = workspaces[device.id] { return existing }
        let live = MobileDeviceWorkspace.Environment(
            frameLibrary: frameLibrary,
            modelLibrary: modelLibrary,
            reportError: { [weak self] message in self?.lastError = message },
            performSurfaceAction: { [weak self] action, device in self?.perform(action, on: device) }
        )
        #if DEBUG
        var environment = live
        if isSample {
            var setup = sampleSetups[device.id] ?? MobileDeviceWorkspace.SampleSetup()
            setup.frames = sampleFrameLibrary
            setup.wifiConnectionTurnedOn = { [weak self, id = device.id] in
                self?.update(id) { $0.physical?.wirelessSetUp = true }
            }
            environment.sample = setup
        }
        #else
        let environment = live
        #endif
        let workspace = MobileDeviceWorkspace(
            device: device,
            connection: connection(forHost: device.id.hostID),
            environment: environment
        )
        workspace.setPictureInPictureStartsAutomatically(pictureInPictureStartsAutomatically)
        workspace.setSceneIsFullScreen(sceneIsFullScreen)
        workspace.restoreFromPictureInPicture = { [weak self] in self?.restoreFromPictureInPicture(device.id) }
        workspaces[device.id] = workspace
        return workspace
    }

    // MARK: Picture in Picture

    /// The app's scene covers its whole screen (`SceneFullScreenReader`). On an iPad the Picture in
    /// Picture window starts only then; an iPhone's scene always does.
    var sceneIsFullScreen = true {
        didSet {
            guard sceneIsFullScreen != oldValue else { return }
            for workspace in workspaces.values { workspace.setSceneIsFullScreen(sceneIsFullScreen) }
        }
    }

    private static let pictureInPictureKey = "TrailRemotePictureInPicture"

    /// Settings › Picture in Picture › Start Automatically: the device's mirror goes on in a window
    /// when the app leaves the foreground. On unless the person turned it off (no key = on).
    var pictureInPictureStartsAutomatically: Bool = UserDefaults.standard.object(
        forKey: "TrailRemotePictureInPicture"
    ) as? Bool ?? true {
        didSet {
            guard pictureInPictureStartsAutomatically != oldValue else { return }
            UserDefaults.standard.set(pictureInPictureStartsAutomatically, forKey: Self.pictureInPictureKey)
            for workspace in workspaces.values {
                workspace.setPictureInPictureStartsAutomatically(pictureInPictureStartsAutomatically)
            }
        }
    }

    fileprivate static let hapticsKey = "TrailRemoteHaptics"

    /// Settings › Haptics: the feedback the app plays for outcomes, keys and gestures
    /// (`MobileFeedback`). On unless the person turned it off (no key = on); the system's own
    /// switch (Sounds & Haptics › System Haptics) turns every haptic off regardless.
    var hapticsEnabled: Bool = UserDefaults.standard.object(forKey: MobileStore.hapticsKey) as? Bool ?? true {
        didSet {
            guard hapticsEnabled != oldValue else { return }
            UserDefaults.standard.set(hapticsEnabled, forKey: Self.hapticsKey)
        }
    }

    /// "Return to app" in the Picture in Picture window: the main window shows that device, unless
    /// the device has its own window, which is already where the person looks.
    func restoreFromPictureInPicture(_ id: RemoteDevice.ID) {
        guard !detachedDeviceIDs.contains(id) else { return }
        selectedDeviceID = id
    }

    /// The device list changed: each workspace takes its device's new state, and the workspace of
    /// a device that left the list (its Mac forgotten, sample data swapped) stops.
    private func syncWorkspaces() {
        var dropped = false
        for (id, workspace) in workspaces {
            if let device = devices.first(where: { $0.id == id }) {
                workspace.update(device)
            } else {
                workspace.close()
                workspaces[id] = nil
                dropped = true
            }
        }
        if dropped { workspaceRevision += 1 }
    }

    private func closeAllWorkspaces() {
        guard !workspaces.isEmpty else { return }
        for workspace in workspaces.values { workspace.close() }
        workspaces = [:]
        workspaceRevision += 1
    }

    func appEnteredBackground() {
        guard streamPauseBackgroundTask == .invalid else { return }
        let workspaces = Array(workspaces.values)
        guard !workspaces.isEmpty else { return }
        for workspace in workspaces { workspace.removeBackgroundedMirrors() }
        // iOS can suspend the app before the grace period and WebSocket close finish.
        streamPauseBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Pause screen streams") { [weak self] in
            MainActor.assumeIsolated { self?.endStreamPauseBackgroundTask() }
        }
        let backgroundTask = streamPauseBackgroundTask
        Task { [weak self] in
            for workspace in workspaces { await workspace.finishVisibilityPause() }
            guard let self, streamPauseBackgroundTask == backgroundTask else { return }
            endStreamPauseBackgroundTask()
        }
    }

    private func endStreamPauseBackgroundTask() {
        guard streamPauseBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(streamPauseBackgroundTask)
        streamPauseBackgroundTask = .invalid
    }

    /// The Mac's connection; one is made for a Mac the catalog has not described (sample data).
    private func connection(forHost hostID: String) -> RemoteHostConnection {
        if let existing = connections[hostID] { return existing }
        let connection = RemoteHostConnection(id: hostID, host: nil, client: nil)
        connections[hostID] = connection
        return connection
    }

    /// Follows the catalog's Macs: a connection per Mac, kept while the same Mac answers through
    /// the same client. A Mac paired again under a new identity gets a new client, so its devices'
    /// workspaces are made again over it, and the views showing them keep showing them.
    private func updateConnections(_ snapshot: HostedCatalogSnapshot) {
        var next: [String: RemoteHostConnection] = [:]
        var replaced: Set<String> = []
        for entry in snapshot.hosts {
            if let existing = connections[entry.id], existing.isCurrent(for: entry) {
                next[entry.id] = existing
            } else {
                if connections[entry.id] != nil { replaced.insert(entry.id) }
                next[entry.id] = RemoteHostConnection(id: entry.id, host: entry.host, client: entry.client)
            }
        }
        for (id, old) in connections where next[id] !== old { old.stop() }
        connections = next
        guard !replaced.isEmpty else { return }
        for (id, old) in workspaces where replaced.contains(id.hostID) {
            old.close()
            workspaces[id] = nil
        }
        workspaceRevision += 1
    }

    private func hostClient(for device: RemoteDevice) -> TrailClient? {
        connections[device.id.hostID]?.client
    }

    func forgetMac(_ host: RemoteHost) {
        #if DEBUG
        if isSample { apply(.pairingSearching); return }
        #endif
        // The row leaves now, in the person's own action: Settings' list removing it later, from
        // the catalog's snapshot while the row's swipe was still open, crashed UIKit ("invalid
        // number of items").
        forgettingHostIDs.insert(host.id)
        hosts.removeAll { $0.id == host.id }
        Task { [weak self, directory] in
            do {
                try await directory.forget(id: host.id)
                self?.updateUSBIdentity()
            } catch {
                Self.log.error("Forgetting a computer failed host=\(host.id, privacy: .hash): \(error: error)")
                self?.lastError = String(localized: TrailErrorWording.message(for: error))
            }
            guard let self else { return }
            forgettingHostIDs.remove(host.id)
            // A failed forget brings the Mac back; a done one is already out of the catalog.
            if let lastSnapshot { apply(lastSnapshot) }
        }
    }

    /// Macs being forgotten: out of the list from the tap until the catalog no longer has them.
    @ObservationIgnored private var forgettingHostIDs: Set<String> = []

    // MARK: - Pairing

    /// A pairing link from outside the app (the Camera app, a message): it only opens a
    /// confirmation; pairing starts when the person confirms (`confirmPendingLink`).
    func open(_ url: URL) {
        guard let link = PairingLink(url) else {
            Self.log.error("Not a Trail pairing link, or not on the local network")
            return
        }
        guard nearbyAttempt == nil, !nearbyOpening else { return }
        pairingTask?.cancel()
        lastPairingAttempt = nil
        isNearbyPairing = false
        pendingLink = link
        pairing = .confirmLink(macName: link.macName, fingerprint: link.fingerprint)
    }

    /// The QR the person just scanned in the app: they chose this Mac, so pairing starts.
    func scanned(_ url: URL) {
        guard let link = PairingLink(url) else {
            pairing = .failed(.generic)
            return
        }
        pair(using: link)
    }

    func confirmPendingLink() {
        guard let link = pendingLink else { return }
        pendingLink = nil
        pair(using: link)
    }

    private var pendingLink: PairingLink?

    /// A pairing link the person copied (Messages, AirDrop, the Mac's "Copy Link"): they chose it,
    /// so pairing starts as after a scan.
    func pasteLink() {
        guard let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text)
        else {
            pairing = .failed(.generic)
            return
        }
        scanned(url)
    }

    func dismissPairing() {
        if let attempt = nearbyAttempt {
            if attempt.cancelling, case .failed(.nearbyUncertain) = pairing {
                addingMac = false
                return
            }
            closeNearby(attempt)
            return
        }
        nearbyOpening = false
        nearbySuspended = false
        nearbyCloseFailure = nil
        isNearbyPairing = false
        pairingTask?.cancel()
        pairingTask = nil
        pairingConfirmation = nil
        pendingLink = nil
        lastPairingAttempt = nil
        addingMac = false
        pairing = .searching
    }

    /// The pairing that failed can be asked again of the same Mac (the link or the Mac nearby).
    var canRetryPairing: Bool { lastPairingAttempt != nil }

    func retryPairing() { lastPairingAttempt?() }

    /// What "Try Again" runs: the last pairing asked for, with the same link or Mac.
    private var lastPairingAttempt: (@MainActor () -> Void)?

    private typealias ShowCode = @Sendable (String) async -> Void
    /// Whether the person said the code matches on this device (nil in a flow with no comparison).
    private typealias Confirmation = TrailRemotePairingConfirmation
    private typealias PairingResult = (record: PairedHostRecord, certificate: Data)

    private func pair(using link: PairingLink) {
        guard nearbyAttempt == nil, !nearbyOpening else { return }
        isNearbyPairing = false
        lastPairingAttempt = { [weak self] in self?.pair(using: link) }
        startPairing(macName: link.macName) { [directory] showCode, confirmation in
            // Before any request: a link claiming a paired Mac's ID under another authority
            // must never replace that Mac's record or certificate.
            try await directory.checkPairing(daemonID: link.daemonID, fingerprint: link.fingerprint)
            return try await Self.runPairing(link, showCode: showCode, confirmation: confirmation)
        }
    }

    /// One request and its pinned endpoint. Only the current attempt may publish a change.
    @MainActor
    private final class NearbyAttempt {
        let mac: RemoteMac
        let resolved: MacResolver.Resolved
        let client: TrailClient
        let ticket: TrailNearbyPairingTicket
        let fingerprint: String
        let spki: Data
        var decision: TrailNearbyPairingDecision
        var cancelling = false
        var saving = false
        var recoveredWait = false
        // Keep the entry for a lost Verify reply at most as long as the Mac keeps
        // results. Clearing it cannot decide the request or authorize a new attempt.
        private var clearEntry: Task<Void, Never>?
        var submitted: String? {
            didSet {
                clearEntry?.cancel()
                clearEntry = nil
                guard submitted != nil else { return }
                clearEntry = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(600))
                    } catch {
                        MobileStore.log.debug("Nearby pairing entry cleanup timer cancelled")
                        return
                    }
                    guard !Task.isCancelled else { return }
                    self?.submitted = nil
                }
            }
        }

        init(
            mac: RemoteMac, resolved: MacResolver.Resolved, client: TrailClient,
            ticket: TrailNearbyPairingTicket, fingerprint: String, spki: Data, decision: TrailNearbyPairingDecision
        ) {
            self.mac = mac
            self.resolved = resolved
            self.client = client
            self.ticket = ticket
            self.fingerprint = fingerprint
            self.spki = spki
            self.decision = decision
        }

        func update(_ operation: TrailNearbyPairingOperation) async throws -> TrailRemotePairingOutcome {
            try await client.updateNearbyPairing(requestID: ticket.requestID, operation: operation)
        }
    }

    func pairNearby(_ mac: RemoteMac) {
        guard nearbyAttempt == nil, !nearbyOpening else { return }
        if let saved = hosts.first(where: { $0.id == mac.id && !$0.state.isTerminal }) {
            dismissPairing()
            if !saved.isUp { reconnect(saved) }
            return
        }
        pairingTask?.cancel()
        pairingConfirmation = nil
        isNearbyPairing = true
        nearbySuspended = false
        lastPairingAttempt = nil
        guard let endpoint = mac.endpoint else {
            pairing = .failed(.nearbyUnavailable)
            return
        }
        #if DEBUG
        if isSample { leaveSample() }
        #endif
        if nearbySearch == .notStarted { startNearbySearch() }
        pairing = .nearby(macName: mac.name, step: .contacting)
        nearbyOpening = true
        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await openNearby(mac, endpoint: endpoint)
            } catch {
                guard !Task.isCancelled else { return }
                nearbyOpening = false
                let failure = Self.nearbyFailure(error, mac: mac)
                if let attempt = nearbyAttempt {
                    // A lost reveal may have opened the Mac window. Close that same request.
                    closeNearby(attempt, failure: failure)
                } else {
                    finishNearby(mac, failure)
                }
            }
        }
    }

    private func openNearby(_ mac: RemoteMac, endpoint: NWEndpoint) async throws {
        let resolved = try await MacResolver.resolve(endpoint)
        try Task.checkCancellation()
        let observation = TrailRemoteAuthorityObservation()
        let client = TrailClient(remote: .trustingAuthorityOnFirstUse(
            host: resolved.host, port: resolved.port, observation: observation
        ))
        let request = try await Self.makeRequest()
        try Task.checkCancellation()
        let ticket = try await client.submitNearbyPairing(
            deviceName: request.deviceName, deviceModel: Self.hardwareModel, signingRequestDER: request.csr
        )
        // An unrevealed ticket cannot show a prompt or grant access. Even on cancellation
        // during submission, give the Mac its slot back as soon as the ticket arrives.
        do {
            try Task.checkCancellation()
            guard let observed = observation.fingerprint,
                  let fingerprint = TrailRemotePairingSAS.bytes(hex: observed),
                  fingerprint.count == TrailRemotePairingSAS.fingerprintLength,
                  let prefix = mac.fingerprintPrefix?.lowercased(), !prefix.isEmpty,
                  observed.hasPrefix(prefix), ticket.daemonID == mac.id
            else { throw PairingStop(failure: .identityChanged) }
            try await directory.checkPairing(daemonID: ticket.daemonID, fingerprint: observed)
            try Task.checkCancellation()
            let nonce = TrailRemotePairingSAS.makeNonce()
            let decision = TrailNearbyPairingDecision(
                ticket: ticket, fingerprint: fingerprint,
                keyHash: TrailRemotePairingSAS.keyHash(subjectPublicKeyInfoDER: request.spki), deviceNonce: nonce
            )
            nearbyAttempt = NearbyAttempt(
                mac: mac, resolved: resolved, client: client, ticket: ticket,
                fingerprint: observed, spki: request.spki, decision: decision
            )
            nearbyOpening = false
            try await client.revealNearbyPairing(requestID: ticket.requestID, deviceNonce: Data(nonce))
        } catch {
            if nearbyAttempt?.ticket.requestID != ticket.requestID {
                Task {
                    do {
                        _ = try await client.updateNearbyPairing(requestID: ticket.requestID, operation: .cancel)
                    } catch {
                        Self.log.debug("Could not close an unrevealed nearby request")
                    }
                }
            }
            throw error
        }
        guard !Task.isCancelled, let attempt = nearbyAttempt else { return }
        if nearbySuspended {
            pairing = .nearby(macName: mac.name, step: .reconciling)
        } else {
            followNearby(attempt, operation: .wait(shown: false, verified: false))
        }
    }

    func verifyNearbyCode(_ code: String) {
        guard case .nearby(_, .entering) = pairing, let attempt = nearbyAttempt,
              !nearbySuspended, attempt.submitted == nil,
              code.utf8.count == NearbyPairingCodeInput.length, code.utf8.allSatisfy({ (48...57).contains($0) })
        else { return }
        pairing = .nearby(macName: attempt.mac.name, step: .verifying)
        attempt.submitted = code
        followNearby(attempt, operation: .verify(code))
    }

    func suspendNearbyPairing() {
        guard case .nearby = pairing else { return }
        nearbySuspended = true
        guard let attempt = nearbyAttempt, !attempt.cancelling, !attempt.saving else { return }
        switch pairing {
        case .nearby(_, .entering), .nearby(_, .waiting):
            pairingTask?.cancel()
            pairing = .nearby(macName: attempt.mac.name, step: .reconciling)
        default:
            break
        }
    }

    func resumeNearbyPairing() {
        nearbySuspended = false
        guard let attempt = nearbyAttempt, !attempt.saving, !attempt.cancelling,
              attempt.submitted == nil, !nearbyOpening else { return }
        if case .nearby(_, .reconciling) = pairing { reconcileNearbyPairing() }
    }

    func reconcileNearbyPairing() {
        guard let attempt = nearbyAttempt, !attempt.saving else { return }
        if case .failed(.nearbyUncertain) = pairing {
            nearbySuspended = false
            attempt.recoveredWait = false
        }
        pairing = .nearby(macName: attempt.mac.name, step: .reconciling)
        followNearby(attempt, operation: attempt.cancelling ? .cancel : .status)
    }

    func restartPairing() {
        guard nearbyAttempt == nil, !nearbyOpening else { return }
        dismissPairing()
        addingMac = true
    }

    /// Replace a suspended wait with a single directed request. A previous task may still
    /// receive a reply, so check cancellation and the attempt again before consuming it.
    private func followNearby(_ attempt: NearbyAttempt, operation: TrailNearbyPairingOperation) {
        pairingTask?.cancel()
        pairingTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await attempt.update(operation)
                guard !Task.isCancelled, let self, nearbyAttempt === attempt else { return }
                if case let .wait(shown, verified) = operation {
                    guard result.state != .pending || result.shown != shown || result.codeVerified != verified else {
                        throw TrailNearbyPairingDecision.Failure.unexpectedResponse
                    }
                    attempt.recoveredWait = false
                }
                try await receiveNearby(result, attempt: attempt)
            } catch {
                guard !Task.isCancelled, let self, nearbyAttempt === attempt else { return }
                nearbyError(error, attempt: attempt, operation: operation)
            }
        }
    }

    private func receiveNearby(_ outcome: TrailRemotePairingOutcome, attempt: NearbyAttempt) async throws {
        // A status read can overtake a Verify whose reply was lost. Do not offer another
        // entry on that request until a late verification can no longer change its outcome.
        if !attempt.cancelling, attempt.submitted != nil, outcome.state == .pending, outcome.codeVerified == false {
            closeNearby(attempt, failure: .nearbyUnavailable)
            return
        }
        let step = try attempt.decision.receive(outcome, entry: attempt.submitted)
        attempt.submitted = nil
        let mac = attempt.mac
        switch step {
        case .contacting, .entering, .waiting:
            guard !attempt.cancelling else { throw TrailNearbyPairingDecision.Failure.unexpectedResponse }
            if nearbySuspended {
                pairing = .nearby(macName: mac.name, step: .reconciling)
                return
            }
            let stage: NearbyPairingStep = switch step {
            case .waiting: .waiting
            case .entering: .entering(incorrect: false)
            default: .contacting
            }
            pairing = .nearby(macName: mac.name, step: stage)
            followNearby(attempt, operation: .wait(shown: outcome.shown, verified: step == .waiting))
        case let .allowed(grant):
            guard TrailRemotePairingRequestBuilder.certificate(grant.certificateDER, certifies: attempt.spki) else {
                throw PairingStop(failure: .identityChanged)
            }
            attempt.saving = true
            let record = PairedHostRecord(
                daemonID: attempt.ticket.daemonID, name: attempt.ticket.macName,
                addresses: [attempt.resolved.host], port: attempt.resolved.port,
                fingerprint: attempt.fingerprint, clientID: grant.clientID, certificateRenewedAt: Date()
            )
            // The catalog can ask for this device's identity as soon as the host is published.
            updateUSBIdentity(pairing: true)
            try await directory.add(record, certificate: grant.certificateDER)
            guard !Task.isCancelled, nearbyAttempt === attempt else { return }
            nearbyAttempt = nil
            pairing = .paired(macName: record.name, hostID: record.daemonID)
        case .expired, .refused, .exhausted:
            if attempt.cancelling {
                nearbyAttempt = nil
                if let failure = nearbyCloseFailure {
                    finishNearby(mac, failure)
                } else {
                    dismissPairing()
                }
            } else if step == .expired {
                finishNearby(mac, .nearbyExpired(macName: mac.name))
            } else {
                finishNearby(mac, step == .exhausted ? .rateLimited : .refused)
            }
        }
    }

    private func nearbyError(_ error: any Error, attempt: NearbyAttempt, operation: TrailNearbyPairingOperation) {
        Self.log.debug("Nearby pairing did not complete")
        let failure = Self.nearbyFailure(error, mac: attempt.mac)
        if attempt.saving {
            updateUSBIdentity()
            finishNearby(attempt.mac, failure)
            return
        }
        if let clientError = error as? TrailClientError {
            if clientError.code == .targetNotFound {
                if attempt.cancelling && nearbyCloseFailure == nil {
                    nearbyAttempt = nil
                    dismissPairing()
                } else {
                    finishNearby(attempt.mac, nearbyCloseFailure ?? .nearbyExpired(macName: attempt.mac.name))
                }
                return
            }
            if case .verify = operation {
                if clientError.details.contains(where: { $0.key == "reason" && $0.value == "pairing_code_mismatch" }) {
                    attempt.submitted = nil
                    pairing = .nearby(
                        macName: attempt.mac.name, step: nearbySuspended ? .reconciling : .entering(incorrect: true)
                    )
                    if !nearbySuspended { followNearby(attempt, operation: .wait(shown: true, verified: false)) }
                    return
                }
                if failure == .rateLimited || failure == .paused {
                    finishNearby(attempt.mac, failure)
                    return
                }
            }
        }
        if failure == .identityChanged || failure == .nearbyUnsupported {
            if attempt.cancelling {
                finishNearby(attempt.mac, failure)
            } else {
                attempt.submitted = nil
                closeNearby(attempt, failure: failure)
            }
            return
        }
        switch operation {
        case .wait, .verify:
            // One read of this exact request, never a replay of the submitted value.
            if case .wait = operation {
                guard !attempt.recoveredWait else {
                    pairing = .failed(.nearbyUncertain)
                    return
                }
                attempt.recoveredWait = true
            }
            reconcileNearbyPairing()
        case .cancel, .status:
            pairing = .failed(.nearbyUncertain)
        }
    }

    private func closeNearby(_ attempt: NearbyAttempt, failure: PairingFailure? = nil) {
        guard !attempt.saving else { return }
        if attempt.cancelling, case .nearby(_, .reconciling) = pairing { return }
        nearbyCloseFailure = failure
        attempt.cancelling = true
        reconcileNearbyPairing()
    }

    private func finishNearby(_ mac: RemoteMac, _ failure: PairingFailure) {
        nearbyAttempt = nil
        nearbyCloseFailure = nil
        nearbyOpening = false
        nearbySuspended = false
        if case .nearbyExpired = failure {
            lastPairingAttempt = { [weak self] in self?.pairNearby(mac) }
        }
        pairing = .failed(failure)
    }

    private static func nearbyFailure(_ error: any Error, mac: RemoteMac) -> PairingFailure {
        if error is HostDirectoryError || error is TrailNearbyPairingDecision.Failure { return .identityChanged }
        if let client = error as? TrailClientError, client.code == .protocolMismatch { return .nearbyUnsupported }
        switch failure(of: error) {
        case .expired: return .nearbyExpired(macName: mac.name)
        case .generic: return .nearbyUnavailable
        case let other: return other
        }
    }

    /// The person says the code on this screen is the one the Mac shows. Nothing is saved until
    /// this AND the Mac's allow have both happened, in either order.
    func confirmCodesMatch() {
        guard case let .awaitingConfirmation(macName, code?, false) = pairing else { return }
        pairingConfirmation?.confirm()
        pairing = .awaitingConfirmation(macName: macName, code: code, codeConfirmed: true)
    }

    /// The codes differ: someone else may be answering for the Mac. Stops, saves nothing.
    func declineCodes() {
        pairingTask?.cancel()
        pairingTask = nil
        pairingConfirmation = nil
        pairing = .failed(.codesDeclined)
    }

    /// Runs a pairing off the main actor, shows the code when the work has one, and on success
    /// saves the Mac and closes the pairing after a moment.
    private func startPairing(
        macName: String,
        work: @escaping @Sendable (@escaping ShowCode, Confirmation) async throws -> PairingResult
    ) {
        pairingTask?.cancel()
        let confirmation = Confirmation()
        pairingConfirmation = confirmation
        // Reaching the Mac needs Local Network: iOS asks now if it never did, and the nearby
        // search starts with it.
        if nearbySearch == .notStarted { startNearbySearch() }
        pairing = .awaitingConfirmation(macName: macName, code: nil, codeConfirmed: false)
        #if DEBUG
        if isSample { leaveSample() }
        #endif
        pairingTask = Task { [weak self, directory] in
            do {
                let paired = try await work({ code in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self?.pairing = .awaitingConfirmation(macName: macName, code: code, codeConfirmed: false)
                    }
                }, confirmation)
                guard let self, !Task.isCancelled else { return }
                // The authority check first, so a Mac already paired under another authority keeps
                // its certificate; then the certificate, since the Mac joins the list only once it
                // can be connected.
                updateUSBIdentity(pairing: true)
                try await directory.add(paired.record, certificate: paired.certificate)
                guard !Task.isCancelled else { return }
                pairing = .paired(macName: paired.record.name, hostID: paired.record.daemonID)
            } catch is CancellationError {
                return
            } catch {
                self?.updateUSBIdentity()
                Self.log.error("Pairing failed: \(error: error)")
                guard let self, !Task.isCancelled else { return }
                pairing = .failed(Self.failure(of: error))
            }
        }
    }

    /// A failure the pairing itself decided (a mismatch, a refusal), carried out of the work.
    private struct PairingStop: Error {
        let failure: PairingFailure
    }

    private nonisolated static func failure(of error: any Error) -> PairingFailure {
        if let stop = error as? PairingStop { return stop.failure }
        if let end = error as? TrailRemotePairingEnd { return end == .refused ? .refused : .expired }
        if let error = error as? TrailClientError {
            let reason = error.details.first { $0.key == "reason" }?.value
            return PairingFailure(reason: reason)
        }
        return .generic
    }

    /// This device's key, name and signing request: what both pairings submit.
    private nonisolated static func makeRequest() async throws -> (deviceName: String, csr: Data, spki: Data) {
        let key = try DeviceKey.clientKey()
        let deviceName = await MainActor.run { UIDevice.current.name }
        let csr = try TrailRemotePairingRequestBuilder.signingRequest(privateKey: key, commonName: deviceName)
        let spki = try TrailRemotePairingRequestBuilder.subjectPublicKeyInfo(privateKey: key)
        return (deviceName, csr, spki)
    }

    /// Submits this device's request on the first address that answers, shows the code, and waits
    /// for the person at the Mac. Returns the Mac to save, with the certificate it issued, once
    /// allowed. A QR's request is allowed at once: no code, no wait.
    private nonisolated static func runPairing(
        _ link: PairingLink,
        showCode: @escaping ShowCode,
        confirmation: Confirmation
    ) async throws -> PairingResult {
        let request = try await makeRequest()
        let expectedCode = TrailRemotePairingRequestBuilder.confirmationCode(secret: link.secret, subjectPublicKeyInfoDER: request.spki)

        var lastError: (any Error)?
        for host in link.hosts {
            let client = TrailClient(remote: TrailRemoteEndpoint(
                host: host, port: link.port, authorityFingerprint: link.fingerprint, clientIdentity: nil
            ))
            let ticket: TrailRemotePairingTicket
            do {
                ticket = try await client.submitRemotePairing(
                    sessionID: link.sessionID,
                    secret: link.secret,
                    deviceName: request.deviceName,
                    deviceModel: Self.hardwareModel,
                    signingRequestDER: request.csr
                )
            } catch {
                lastError = error
                continue
            }
            // The Mac computed the code from the same secret and key; a mismatch is not our Mac.
            guard ticket.confirmationCode == expectedCode else {
                throw TrailClientError(code: .forbidden, message: "The computer's confirmation code does not match.")
            }
            // A QR is allowed at once and has no code; a link's code is compared on both screens.
            let compares = ticket.kind != .qr
            // The Mac shows first: the code appears here only once its approval is on the Mac's screen.
            var revealCode: (@Sendable () async -> Void)?
            if compares { revealCode = { await showCode(expectedCode) } }
            let allowed = try await TrailRemotePairingDecision.wait(
                read: { try await client.readRemotePairing(requestID: ticket.requestID) },
                confirmation: compares ? confirmation : nil,
                onShown: revealCode
            )
            guard TrailRemotePairingRequestBuilder.certificate(allowed.certificateDER, certifies: request.spki) else {
                throw PairingStop(failure: .identityChanged)
            }
            var addresses = link.hosts
            addresses.removeAll { $0 == host }
            let record = PairedHostRecord(
                daemonID: link.daemonID,
                name: link.macName,
                addresses: [host] + addresses,
                port: link.port,
                fingerprint: link.fingerprint,
                clientID: allowed.clientID,
                certificateRenewedAt: Date()
            )
            return (record, allowed.certificateDER)
        }
        throw lastError ?? TrailClientError(code: .daemonUnavailable, message: "No address of the computer answered.")
    }

    /// `iPhone18,1`: what the Mac shows beside the device's name.
    private nonisolated static var hardwareModel: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // MARK: - Certificate renewal

    /// Asks a Mac for a fresh client certificate when the current one is a week old, each time its
    /// connection comes up. Nobody is asked anything: the Mac answers the device its certificate
    /// already authenticates. Open connections keep the certificate they started with; the new one
    /// serves from the next launch on. A failure waits for the next connection.
    private func renewCertificateIfDue(hostID: String, using client: TrailClient) {
        renewalTasks[hostID]?.cancel()
        renewalTasks[hostID] = Task { [directory] in
            do {
                guard let record = try await directory.pairedRecords().first(where: { $0.daemonID == hostID }),
                      TrailRemoteCertificateRenewal.isDue(renewedAt: record.certificateRenewedAt)
                else { return }
                let renewed = try await client.renewRemoteClientCertificate()
                try Task.checkCancellation()
                // The Mac was forgotten while it answered: its certificate is not ours to keep.
                guard try await directory.pairedRecords().contains(where: { $0.daemonID == hostID }) else { return }
                try await directory.storeCertificate(
                    renewed.certificateDER, id: hostID, renewedAt: Date(), expiresAt: renewed.expiresAt
                )
                Self.log.info("Client certificate renewed host=\(hostID, privacy: .hash)")
            } catch is CancellationError {
                return
            } catch {
                Self.log.debug(
                    "Client certificate renewal failed host=\(hostID, privacy: .hash): \(error: error)"
                )
            }
        }
    }

    private static func orderKey(_ descriptor: DeviceDescriptor) -> DeviceListOrder.Key {
        DeviceListOrder.Key(
            isAndroid: descriptor.platform == .android,
            name: descriptor.name,
            runtime: descriptor.runtime,
            id: descriptor.deviceID
        )
    }

    static func device(from hosted: HostedDevice) -> RemoteDevice {
        let descriptor = hosted.descriptor
        let state: RemoteDevice.State = switch descriptor.observedState {
        case .started: .started
        case .transitioning: .starting
        case .unavailable: .unavailable
        case .stopped, .unknown: .stopped
        }
        let version = DeviceRuntimeName.version(descriptor.runtime) ?? ""
        var device = RemoteDevice(
            id: hosted.id,
            name: descriptor.name,
            platform: descriptor.platform,
            family: DeviceFamily(hardwareModel: descriptor.hardwareModel, deviceName: descriptor.name),
            hardwareModel: descriptor.hardwareModel,
            version: version,
            state: state,
            hostState: hosted.hostState,
            heldByOtherTrail: descriptor.holder?.dataHome
        )
        device.reportedDisplayState = descriptor.displayState
        if descriptor.environment == .physical {
            let usage = descriptor.usage
            device.physical = RemoteDevice.Physical(
                usage: usage?.state ?? .free,
                usageRequested: usage?.requested ?? false,
                failureCode: usage?.failureCode,
                failureReason: usage?.failureReason,
                hasAgentOrCLIClient: usage?.clients.contains(where: \.interruptsWhenUseStops) ?? false,
                transports: descriptor.physicalConnection?.transports ?? [],
                activeTransport: descriptor.physicalConnection?.activeTransport,
                lastTransport: descriptor.lastTransport,
                isConnected: descriptor.presence != .disconnected,
                diagnosticCode: descriptor.diagnostic?.code,
                diagnosticMinimumVersion: descriptor.diagnostic?.fields
                    .first { $0.key == "minimumMajorVersion" || $0.key == "minimumSdkLevel" }
                    .flatMap { Int($0.value) },
                wirelessSetUp: descriptor.physicalConnection?.wirelessSetUp
            )
        }
        return device
    }

    // MARK: - Device actions

    /// What a notice over the device asks of its Mac (`DeviceSurfaceOverlay`), as its menus do.
    func perform(_ action: DeviceSurfaceAction, on device: RemoteDevice) {
        switch action {
        case .start: start(device)
        case .retry, .retryMirror: retry(device)
        case .takeOver: takeOver(device)
        case .use: use(device)
        case .stopUsing: requestStopUsing(device)
        case .showScreen: workspace(for: device).showScreen()
        case .reopenThroughTrail, .requestCameraAccess, .openCameraSettings:
            // Host-only macOS actions (Emulator boot or iOS 26 CMIO Camera permission on the Mac).
            Self.log.debug("Host-only surface action ignored on mobile client device=\(device.id.stringValue, privacy: .hash)")
        }
    }

    /// The action each device waits on the Mac for, from the tap until the Mac answers (or refuses):
    /// the surface shows it and the menus are disabled meanwhile.
    private(set) var pendingDeviceActions: [RemoteDevice.ID: RemoteDeviceAction] = [:]

    /// Counts the devices that became ready after this iPhone asked for it (Start, Restart, Use),
    /// for the haptic: the boot takes a while and the person looks away. Never for a change that
    /// came from elsewhere (the Mac, the CLI, an agent), nor while the app is not in front.
    private(set) var deviceReadyCount = 0
    /// Devices this iPhone asked to be ready, by whether they were seen busy since (a restart
    /// that is ready again before the Mac says otherwise is not a finish).
    private var awaitingReady: [RemoteDevice.ID: AwaitingReady] = [:]

    private struct AwaitingReady {
        var sawBusy: Bool
        let since = Date()
        /// A change this long after the tap is not the tap's: the Mac, the CLI or an agent did it.
        var isExpired: Bool { Date().timeIntervalSince(since) > 180 }
    }

    /// Called with each new device list: a device asked for earlier that is ready now, after
    /// having been busy, plays the haptic once.
    private func resolveAwaitingReady() {
        guard !awaitingReady.isEmpty else { return }
        for (id, waiting) in awaitingReady {
            guard !waiting.isExpired, let device = devices.first(where: { $0.id == id }) else {
                awaitingReady[id] = nil
                continue
            }
            let ready = device.displayState == .on || device.displayState == .inUse
            if !ready {
                awaitingReady[id]?.sawBusy = true
            } else if waiting.sawBusy {
                awaitingReady[id] = nil
                if UIApplication.shared.applicationState == .active { deviceReadyCount += 1 }
            }
        }
    }

    private func setPending(_ action: RemoteDeviceAction?, for device: RemoteDevice) {
        pendingDeviceActions[device.id] = action
        workspace(for: device).pendingAction = action
    }

    func takeOver(_ device: RemoteDevice) {
        let workspace = workspace(for: device)
        perform(device, action: .takeOver) { client in
            await workspace.stopWatchForTakeOver()
            _ = try await client.takeOverDevice(deviceID: device.id.deviceID)
        } sample: {
            $0.heldByOtherTrail = nil
        }
    }

    /// Use: Trail on the Mac opens the physical device (its Session, then the mirror). The card
    /// says Opening from the tap until the Mac's first word.
    func use(_ device: RemoteDevice) {
        perform(device, action: .use, becomesReady: true) { client in _ = try await client.useDevice(deviceID: device.id.deviceID) } sample: {
            $0.physical?.usage = .inUse
            $0.physical?.usageRequested = true
        }
    }

    /// Stop Using: the Mac closes the physical device; whatever else works on it is interrupted.
    func stopUsing(_ device: RemoteDevice) {
        awaitingReady[device.id] = nil
        perform(device, action: .stopUsing) { client in _ = try await client.releaseDevice(deviceID: device.id.deviceID) } sample: {
            $0.physical?.usage = .free
            $0.physical?.usageRequested = false
        }
    }

    /// Stop Using from a menu or a card: asks first when an agent or a CLI command works on the
    /// device, since stopping interrupts it; the tap is the consent otherwise.
    func requestStopUsing(_ device: RemoteDevice) {
        guard device.canStopUsing else { return }
        if device.physical?.hasAgentOrCLIClient == true {
            stopUsingRequest = device.id
        } else {
            stopUsing(device)
        }
    }

    /// The device whose Stop Using waits for an answer.
    var stopUsingRequest: RemoteDevice.ID?

    func restart(_ device: RemoteDevice) {
        perform(device, action: .restart, becomesReady: true) { client in _ = try await client.restartDevice(deviceID: device.id.deviceID) } sample: { _ in }
    }

    func start(_ device: RemoteDevice) {
        perform(device, action: nil, becomesReady: true) { client in _ = try await client.startDevice(deviceID: device.id.deviceID) } sample: {
            $0.state = .started
        }
    }

    func shutDown(_ device: RemoteDevice) {
        awaitingReady[device.id] = nil
        perform(device, action: .shutDown) { client in _ = try await client.stopDevice(deviceID: device.id.deviceID) } sample: {
            $0.state = .stopped
        }
    }

    /// Runs `live` against the device's Mac; its list change arrives on the observation. With sample
    /// data, applies `sample`. `action` is pending from now until the request ends, and a second
    /// action on the same device waits for it.
    private func perform(
        _ device: RemoteDevice,
        action: RemoteDeviceAction?,
        becomesReady: Bool = false,
        live: @escaping @Sendable (TrailClient) async throws -> Void,
        sample: (inout RemoteDevice) -> Void
    ) {
        if let busy = pendingDeviceActions[device.id] {
            Self.log.debug("Device action ignored: \(busy, privacy: .public) is pending device=\(device.id.stringValue, privacy: .hash)")
            return
        }
        #if DEBUG
        if isSample {
            update(device.id, sample)
            return
        }
        #endif
        guard let client = hostClient(for: device) else {
            Self.log.error("Device action dropped: no connection to the computer device=\(device.id.stringValue, privacy: .hash)")
            lastError = String(localized: "error.mac_not_connected")
            return
        }
        if case .stopped = device.state, !device.isPhysical {
            // Shown at once; the daemon's word replaces it on the next list.
            update(device.id) {
                $0.state = .starting
                $0.reportedDisplayState = nil
            }
        }
        if let action { setPending(action, for: device) }
        if becomesReady {
            // A virtual device turned on shows Starting at once; the others are seen busy on a list.
            awaitingReady[device.id] = AwaitingReady(sawBusy: isNotReady(device.id))
        }
        Task {
            do {
                try await live(client)
                // The Mac's device list follows on the observation; nothing is read again here.
            } catch {
                Self.log.error("Device action failed: \(error: error)")
                lastError = String(localized: TrailErrorWording.message(for: error))
                awaitingReady[device.id] = nil
                // The Mac did not do it: back to what it last said.
                rebuildDevices()
            }
            if action != nil { setPending(nil, for: device) }
        }
    }

    /// Whether the device is not ready right now (starting, opening, off, free): what the list
    /// shows after the tap already counts as busy.
    private func isNotReady(_ id: RemoteDevice.ID) -> Bool {
        guard let device = devices.first(where: { $0.id == id }) else { return false }
        return device.displayState != .on && device.displayState != .inUse
    }

    private func update(_ id: RemoteDevice.ID, _ change: (inout RemoteDevice) -> Void) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        change(&devices[index])
    }

    // MARK: - Sample data (DEBUG)

    #if DEBUG
    /// A state of the whole app the layout must handle, picked from the debug States picker or
    /// `-TrailMobileScenario <rawValue>`. Grouped: pairing, Macs and the list, the device's surface.
    enum Scenario: String, CaseIterable, Identifiable {
        // Pairing
        case pairingSearching
        case pairingFound
        case pairingLink
        case pairingAwaitingConfirmation
        case pairingAwaitingNoCode
        case pairingCodeConfirmed
        case pairingPaired
        case pairingFailed
        case pairingNearbyFailed
        case pairingFailedBusy
        case pairingFailedRateLimited
        case pairingFailedPaused
        case pairingFailedRemoteAccessOff
        case pairingFailedRefused
        case pairingFailedExpired
        case pairingFailedIdentityChanged
        case pairingFailedCodesDeclined
        case localNetworkNotAsked
        case localNetworkDenied
        case nearbyMac
        // Macs and the list
        case live
        case noSelection
        case macWithoutDevices
        case searchNoResults
        case filterIOS
        case manyDevices
        case twoMacs
        case twoMacsOneDown
        case twoMacsOneReconnecting
        case allMacsDown
        case macUnreachable
        case macAwayFromNetwork
        case macIncompatible
        case macRevoked
        // The device's surface and the mirror's link
        case connecting
        case reconnecting
        case deviceOff
        case deviceStarting
        case deviceStopping
        case deviceRestarting
        case heldByOtherTrail
        case takingOver
        case preparing
        case preparingInput
        case workspaceFailed
        case mirrorLost
        case inputUnavailable
        // Physical devices
        case physicalFree
        case physicalFreeWifi
        case physicalOpening
        case physicalInUse
        case physicalRotationLocked
        case physicalReconnecting
        case physicalMirrorReconnecting
        case physicalFailed
        case physicalUntrusted
        case physicalLocked
        case physicalOldOS
        case physicalDisconnected
        case physicalHeld
        case physicalStopUsingAsk
        case mirrorTaken
        case cableConnected
        case cableDisconnected
        // A Scenario on the device
        case scenarioRunning
        case scenarioRunningByAgent
        case scenarioFailed

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pairingSearching: "Pairing: searching"
            case .pairingFound: "Pairing: computers found"
            case .pairingLink: "Pairing: Link"
            case .pairingAwaitingConfirmation: "Pairing: confirm on computer"
            case .pairingAwaitingNoCode: "Pairing: sending request"
            case .pairingCodeConfirmed: "Pairing: code confirmed"
            case .pairingPaired: "Pairing: Paired"
            case .pairingFailed: "Pairing failed"
            case .pairingNearbyFailed: "Pairing failed (nearby)"
            case .pairingFailedBusy: "Pairing failed: computer busy"
            case .pairingFailedRateLimited: "Pairing failed: too many attempts"
            case .pairingFailedPaused: "Pairing failed: paused"
            case .pairingFailedRemoteAccessOff: "Pairing failed: remote access off"
            case .pairingFailedRefused: "Pairing failed: refused"
            case .pairingFailedExpired: "Pairing failed: expired"
            case .pairingFailedIdentityChanged: "Pairing failed: identity changed"
            case .pairingFailedCodesDeclined: "Pairing failed: codes differ"
            case .localNetworkNotAsked: "Local Network: Not Asked"
            case .localNetworkDenied: "Local Network: Off"
            case .nearbyMac: "Computer Nearby"
            case .live: "Live"
            case .noSelection: "No device selected"
            case .macWithoutDevices: "Computer without devices"
            case .searchNoResults: "Search: no results"
            case .filterIOS: "Filter: iOS only"
            case .manyDevices: "Many devices"
            case .twoMacs: "Two Computers"
            case .twoMacsOneDown: "Two Computers: one unreachable"
            case .twoMacsOneReconnecting: "Two Computers: one reconnecting"
            case .allMacsDown: "All Computers Unreachable"
            case .macUnreachable: "Computer: Trail Not Answering"
            case .macAwayFromNetwork: "Computer Away from Network"
            case .macIncompatible: "Computer Needs an Update"
            case .macRevoked: "Computer Forgot This Device"
            case .connecting: "Connecting"
            case .reconnecting: "Reconnecting"
            case .deviceOff: "Device off"
            case .deviceStarting: "Device starting"
            case .deviceStopping: "Device shutting down"
            case .deviceRestarting: "Device restarting"
            case .heldByOtherTrail: "Held by another Trail"
            case .takingOver: "Taking over"
            case .preparing: "Preparing device"
            case .preparingInput: "Preparing input"
            case .workspaceFailed: "Couldn’t open device"
            case .mirrorLost: "Mirror disconnected"
            case .inputUnavailable: "Input unavailable"
            case .physicalFree: "Physical: Connected via USB"
            case .physicalFreeWifi: "Physical: Connected via Wi-Fi"
            case .physicalOpening: "Physical: Opening"
            case .physicalInUse: "Physical: In Use"
            case .physicalRotationLocked: "Physical: Rotation Locked"
            case .physicalReconnecting: "Physical: Reconnecting"
            case .physicalMirrorReconnecting: "Physical: Mirror Reconnecting via USB"
            case .physicalFailed: "Physical: Couldn’t Open"
            case .physicalUntrusted: "Physical: Not Trusted"
            case .physicalLocked: "Physical: Locked"
            case .physicalOldOS: "Physical: OS Too Old"
            case .physicalDisconnected: "Physical: Disconnected"
            case .physicalHeld: "Physical: In Use by Another Trail"
            case .physicalStopUsingAsk: "Physical: Stop Using Asks"
            case .mirrorTaken: "Screen in Use by Another App"
            case .cableConnected: "Cable Connected"
            case .cableDisconnected: "Cable Disconnected"
            case .scenarioRunning: "Scenario running"
            case .scenarioRunningByAgent: "Scenario running, started by an agent"
            case .scenarioFailed: "The scenario failed"
            }
        }

        /// Whether the sample has the second Mac ("Studio Mac") beside the first.
        var hasTwoMacs: Bool {
            switch self {
            case .twoMacs, .twoMacsOneDown, .twoMacsOneReconnecting, .allMacsDown: true
            default: false
            }
        }

        /// The scenario is about the device list (B), not the selected device's mirror.
        var isListState: Bool {
            switch self {
            case .macWithoutDevices, .searchNoResults, .filterIOS, .manyDevices, .twoMacs, .twoMacsOneDown,
                 .twoMacsOneReconnecting, .allMacsDown, .macUnreachable, .macAwayFromNetwork, .macIncompatible,
                 .macRevoked:
                true
            default: false
            }
        }

        /// The pairing failure the scenario shows, when it is one.
        var pairingFailure: PairingFailure? {
            switch self {
            case .pairingFailed: .generic
            case .pairingNearbyFailed: .noApprover
            case .pairingFailedBusy: .busy
            case .pairingFailedRateLimited: .rateLimited
            case .pairingFailedPaused: .paused
            case .pairingFailedRemoteAccessOff: .remoteAccessOff
            case .pairingFailedRefused: .refused
            case .pairingFailedExpired: .expired
            case .pairingFailedIdentityChanged: .identityChanged
            case .pairingFailedCodesDeclined: .codesDeclined
            default: nil
            }
        }
    }

    /// `-TrailMobilePresent <rawValue>`: a screen opened over the scenario at launch.
    enum Presentation: String, CaseIterable {
        case settings
        case addMac
        case scanner
        /// Full Screen on the selected device, and it stays (`-TrailMobileFullScreenDemo` leaves).
        case fullScreen
        /// The selected device is in its own window: the main window shows its notice.
        case detached
    }

    /// What the device list starts with in a scenario (the search text and platform filter are
    /// the list's own state, seeded from here).
    struct DebugListFilter: Equatable {
        var query = ""
        var platform: DeviceFilter.Platform = .all
    }

    private(set) var scenario: Scenario?

    /// Debug: every step the pairing sheet can show, in the order a pairing goes, then each
    /// failure; the first is the Macs to pair with. Stepping through them changes only the
    /// sheet's content, so its height animates as it does in a real pairing.
    private var debugPairingSteps: [PairingPhase] {
        let name = "Ada’s MacBook Pro"
        let failures: [PairingFailure] = [
            .generic, .noApprover, .busy, .rateLimited, .paused, .remoteAccessOff,
            .refused, .expired, .identityChanged, .codesDeclined,
        ]
        return [
            .searching,
            .confirmLink(macName: name, fingerprint: "9f2c41d07ab3e8155c0a7d1e64b29f3081d5a6c7e2f4b09a13c8d7e6f5a4b3c2"),
            .awaitingConfirmation(macName: name, code: nil, codeConfirmed: false),
            .awaitingConfirmation(macName: name, code: "482913", codeConfirmed: false),
            .awaitingConfirmation(macName: name, code: "482913", codeConfirmed: true),
            .paired(macName: name, hostID: Self.sampleHostID),
        ] + failures.map(PairingPhase.failed)
    }

    /// Debug: the sample Mac joined for the Connected step (`debugStepPairing`).
    @ObservationIgnored private var debugPairedSampleMac = false

    /// Debug: where the pairing sheet is among `debugPairingSteps`, as "3/18".
    var debugPairingStepLabel: String {
        let steps = debugPairingSteps
        let index = steps.firstIndex(of: pairing) ?? 0
        return "\(index + 1)/\(steps.count)"
    }

    /// Debug: the pairing sheet one step forward or back (`debugPairingSteps`, wrapping around),
    /// sample data first.
    func debugStepPairing(by delta: Int) {
        if !isSample { apply(.pairingFound) }
        let steps = debugPairingSteps
        let index = steps.firstIndex(of: pairing) ?? 0
        let next = steps[(index + delta + steps.count) % steps.count]
        addingMac = true
        // Connected shows what the Mac brought: its sample devices, gone again on the next step.
        if case .paired = next, hosts.isEmpty {
            hosts = [RemoteHost(id: Self.sampleHostID, name: "Ada’s MacBook Pro", state: .connected(protocolVersion: .current))]
            devices = Self.banded(Self.sampleDevices)
            debugPairedSampleMac = true
        } else if debugPairedSampleMac {
            debugPairedSampleMac = false
            hosts = []
            devices = []
            selectedDeviceID = nil
        }
        if case .failed = next {
            // As after a real attempt: the failure offers to try again.
            lastPairingAttempt = { [weak self] in self?.pairing = next }
        }
        pairing = next
    }

    /// The Full Screen request of `-TrailMobilePresent fullScreen`, read by the mirror.
    private(set) var debugPresentation: Presentation?
    /// What each sample device's workspace starts with (`MobileDeviceWorkspace.SampleSetup`): the
    /// state no Mac feeds, read when the workspace is made.
    @ObservationIgnored private var sampleSetups: [RemoteDevice.ID: MobileDeviceWorkspace.SampleSetup] = [:]

    /// `-TrailMobileSampleFrames <folder>`: real shells for the sample devices, one
    /// `DeviceFrameLibrary` file per sample device id. The capture script fills the folder from the
    /// shells Trail Desktop keeps on this Mac, so no device artwork lives in the repository.
    @ObservationIgnored private lazy var sampleFrameLibrary: DeviceFrameLibrary? =
        UserDefaults.standard.string(forKey: "TrailMobileSampleFrames").map {
            DeviceFrameLibrary(directory: URL(fileURLWithPath: $0, isDirectory: true))
        }
    private(set) var debugListFilter = DebugListFilter()
    /// The pairing screen opens its QR scanner once (`-TrailMobilePresent scanner`).
    var debugOpensScanner = false

    /// Swaps in sample data for `scenario`; the Mac connections (if any) stop.
    func apply(_ scenario: Scenario) {
        catalogTask?.cancel()
        catalogTask = nil
        Task { [catalog] in await catalog.stop() }
        pairingTask?.cancel()
        if let attempt = nearbyAttempt {
            Task {
                do {
                    _ = try await attempt.update(.cancel)
                } catch {
                    Self.log.debug("Could not close nearby pairing before sample data")
                }
            }
        }
        nearbyAttempt = nil
        nearbyOpening = false
        nearbySuspended = false
        nearbyCloseFailure = nil
        isNearbyPairing = false
        // No real search runs beside sample data: it would overwrite the state shown.
        isSample = true
        browser?.stop()
        browser = nil
        networkMonitor?.cancel()
        networkMonitor = nil
        networkMonitorID = nil
        lastNetworkPath = nil
        for discovery in rediscoveries.values { discovery.task.cancel() }
        rediscoveries.removeAll()
        lastSnapshot = nil
        // Each scenario starts from fresh workspaces and connections: nothing of the last one stays.
        closeAllWorkspaces()
        connections = [:]
        sampleSetups = [:]
        self.scenario = scenario
        debugPresentation = nil
        debugListFilter = DebugListFilter()
        detachedDeviceIDs = []
        let sampleHost = RemoteHost(id: Self.sampleHostID, name: "Ada’s MacBook Pro", state: .connected(protocolVersion: .current))
        let otherHost = RemoteHost(id: Self.sampleOtherHostID, name: "Studio Mac", state: .connected(protocolVersion: .current))
        hostsLoaded = true
        hosts = [sampleHost]
        devices = Self.banded(Self.sampleDevices)
        stopUsingRequest = nil
        if scenario.hasTwoMacs {
            hosts.append(otherHost)
            devices += Self.sampleOtherDevices
        }
        if scenario == .manyDevices { devices = Self.manyDevices }
        discoveredMacs = []
        nearbySearch = .searching
        pairing = .searching
        addingMac = false
        if selectedDeviceID == nil || !devices.contains(where: { $0.id == selectedDeviceID }) {
            selectedDeviceID = devices.first?.id
        }

        if let failure = scenario.pairingFailure {
            hosts = []
            devices = []
            selectedDeviceID = nil
            pairing = .failed(failure)
            // As after a real attempt: the failure offers to try the same Mac again.
            lastPairingAttempt = { [weak self] in self?.pairing = .failed(failure) }
            return
        }

        // A surface over the selected device that this client cannot feed yet: its mirror shows
        // it instead of the resolved one.
        var surface: DeviceSurface?
        defer {
            if let surface, let selectedDeviceID {
                sampleSetups[selectedDeviceID, default: .init()].surface = surface
            }
        }
        // A state of the list: on iPhone a selection would push the mirror over it.
        if scenario.isListState, UIDevice.current.userInterfaceIdiom == .phone {
            selectedDeviceID = nil
        }
        switch scenario {
        case .pairingSearching:
            hosts = []
            devices = []
        case .pairingFound:
            hosts = []
            devices = []
            pairing = .found
            // One takes a nearby request now; the other has Trail closed.
            discoveredMacs = [
                RemoteMac(id: Self.sampleHostID, name: sampleHost.name, nearbyAvailable: true),
                RemoteMac(id: Self.sampleOtherHostID, name: otherHost.name),
            ]
        case .pairingLink:
            hosts = []
            devices = []
            pairing = .confirmLink(
                macName: sampleHost.name,
                fingerprint: "9f2c41d07ab3e8155c0a7d1e64b29f3081d5a6c7e2f4b09a13c8d7e6f5a4b3c2"
            )
        case .pairingPaired:
            selectedDeviceID = nil
            pairing = .paired(macName: sampleHost.name, hostID: sampleHost.id)
        case .pairingAwaitingConfirmation:
            hosts = []
            devices = []
            pairing = .awaitingConfirmation(macName: sampleHost.name, code: "482913", codeConfirmed: false)
        case .pairingAwaitingNoCode:
            hosts = []
            devices = []
            pairing = .awaitingConfirmation(macName: sampleHost.name, code: nil, codeConfirmed: false)
        case .pairingCodeConfirmed:
            hosts = []
            devices = []
            pairing = .awaitingConfirmation(macName: sampleHost.name, code: "482913", codeConfirmed: true)
        case .localNetworkNotAsked:
            hosts = []
            devices = []
            nearbySearch = .notStarted
        case .localNetworkDenied:
            hosts = []
            devices = []
            nearbySearch = .denied
        case .nearbyMac:
            // The device list stays focused on paired Macs even if another Mac is nearby.
            selectedDeviceID = nil
            discoveredMacs = [
                RemoteMac(id: Self.sampleHostID, name: sampleHost.name),
                RemoteMac(id: Self.sampleOtherHostID, name: otherHost.name, nearbyAvailable: true),
            ]
        case .live, .manyDevices, .twoMacs:
            break
        case .noSelection:
            selectedDeviceID = nil
        case .macWithoutDevices:
            devices = []
            selectedDeviceID = nil
        case .searchNoResults:
            debugListFilter = DebugListFilter(query: "zzzz")
        case .filterIOS:
            debugListFilter = DebugListFilter(platform: .iOS)
        case .twoMacsOneDown:
            setHostState(Self.sampleOtherHostID, Self.sampleDown)
            discoveredMacs = [RemoteMac(id: Self.sampleOtherHostID, name: otherHost.name)]
        case .twoMacsOneReconnecting:
            setHostState(Self.sampleOtherHostID, .connecting)
        case .allMacsDown:
            setHostState(Self.sampleHostID, Self.sampleDown)
            setHostState(Self.sampleOtherHostID, Self.sampleDown)
            selectedDeviceID = nil
        case .macUnreachable:
            setHostState(Self.sampleHostID, Self.sampleDown)
            // Bonjour still sees it: Trail on the Mac is what does not answer.
            discoveredMacs = [RemoteMac(id: Self.sampleHostID, name: sampleHost.name)]
        case .macAwayFromNetwork:
            setHostState(Self.sampleHostID, Self.sampleDown)
        case .macIncompatible:
            setHostState(Self.sampleHostID, .incompatible(daemon: nil))
        case .macRevoked:
            setHostState(Self.sampleHostID, .revoked)
        case .connecting:
            connection(forHost: Self.sampleHostID).link = .connecting
        case .reconnecting:
            connection(forHost: Self.sampleHostID).link = .reconnecting
        case .deviceOff:
            setSelected { $0.state = .stopped }
        case .deviceStarting:
            setSelected { $0.state = .starting }
        case .heldByOtherTrail:
            setSelected { $0.heldByOtherTrail = "Trail-dev/a1b2c3" }
        case .deviceStopping:
            surface = .stopping
        case .deviceRestarting:
            surface = .restarting
        case .takingOver:
            surface = .takingOver
        case .preparing:
            surface = .preparing
        case .preparingInput:
            surface = .preparingInput
        case .workspaceFailed:
            surface = .workspaceFailed(DeviceSurfaceFailure(token: "sample"))
        case .mirrorLost:
            surface = .mirrorLost(DeviceSurfaceFailure(token: "sample"))
        case .inputUnavailable:
            surface = .inputUnavailable(DeviceSurfaceFailure(token: "sample"))
        case .physicalFree:
            selectPhysical("phys-moto")
        case .physicalFreeWifi:
            selectPhysical("phys-iphone")
        case .physicalOpening:
            selectPhysical("phys-moto") { $0.usage = .opening; $0.usageRequested = true }
        case .physicalInUse:
            selectPhysical("phys-moto") { $0.usage = .inUse; $0.usageRequested = true }
            sampleSetups[Self.sampleID("phys-moto"), default: .init()].rotationLock =
                DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil)
        case .physicalRotationLocked:
            selectPhysical("phys-moto") { $0.usage = .inUse; $0.usageRequested = true }
            sampleSetups[Self.sampleID("phys-moto"), default: .init()].rotationLock =
                DeviceRotationLockState(automatic: false, changedByTrail: true, lockedTurns: 0)
        case .physicalReconnecting:
            selectPhysical("phys-moto") { $0.usage = .reconnecting; $0.usageRequested = true }
        case .physicalMirrorReconnecting:
            selectPhysical("phys-moto") { $0.usage = .inUse; $0.usageRequested = true }
            connection(forHost: Self.sampleHostID).link = .reconnecting
        case .physicalFailed:
            selectPhysical("phys-moto") { $0.usage = .failed; $0.usageRequested = true; $0.failureCode = "device_not_ready" }
        case .physicalUntrusted:
            selectPhysical("phys-moto") { $0.diagnosticCode = "device_untrusted" }
            setSelected { $0.state = .unavailable }
        case .physicalLocked:
            selectPhysical("phys-iphone") { $0.diagnosticCode = "requires_unlock" }
            setSelected { $0.state = .unavailable }
        case .physicalOldOS:
            selectPhysical("phys-moto") { $0.diagnosticCode = "os_version_unsupported"; $0.diagnosticMinimumVersion = 29 }
            setSelected { $0.state = .unavailable }
        case .physicalDisconnected:
            selectPhysical("phys-galaxy")
        case .physicalHeld:
            selectPhysical("phys-moto")
            setSelected { $0.heldByOtherTrail = "Trail-dev/a1b2c3" }
        case .physicalStopUsingAsk:
            selectPhysical("phys-moto") { $0.usage = .inUse; $0.usageRequested = true; $0.hasAgentOrCLIClient = true }
            stopUsingRequest = selectedDeviceID
        case .mirrorTaken:
            selectPhysical("phys-iphone") { $0.usage = .inUse; $0.usageRequested = true }
            surface = .mirrorTaken
        case .cableConnected, .cableDisconnected:
            selectPhysical("phys-moto") { $0.usage = .inUse; $0.usageRequested = true }
            // Held for the capture: the real notice leaves by itself.
            sampleSetups[Self.sampleID("phys-moto"), default: .init()].cable =
                scenario == .cableConnected ? .connected : .disconnected(continuesOverWifi: false)
        case .scenarioRunning, .scenarioRunningByAgent, .scenarioFailed:
            guard let selectedDeviceID else { break }
            sampleSetups[selectedDeviceID, default: .init()].scenarioRuns = SampleScenarioRun.states(
                startedByAgent: scenario == .scenarioRunningByAgent,
                fails: scenario == .scenarioFailed
            )
        case .pairingFailed, .pairingNearbyFailed, .pairingFailedBusy, .pairingFailedRateLimited,
             .pairingFailedPaused, .pairingFailedRemoteAccessOff,
             .pairingFailedRefused, .pairingFailedExpired, .pairingFailedIdentityChanged, .pairingFailedCodesDeclined:
            break // Handled above.
        }
        // No Mac, no device: nothing stays selected behind the pairing sheet.
        if hosts.isEmpty { selectedDeviceID = nil }
    }

    /// Opens `presentation` over the scenario just applied (launch argument `-TrailMobilePresent`).
    private func present(_ presentation: Presentation) {
        switch presentation {
        case .settings:
            showsSettings = true
        case .addMac:
            addingMac = true
        case .scanner:
            debugOpensScanner = true
            // With Macs paired, the scanner opens from the add-another-Mac sheet.
            if !hosts.isEmpty { addingMac = true }
        case .fullScreen:
            debugPresentation = .fullScreen
        case .detached:
            // Only where this app shows several windows (iPad).
            if let selectedDeviceID, UIApplication.shared.supportsMultipleScenes {
                detachedDeviceIDs.insert(selectedDeviceID)
            }
        }
    }

    private static let sampleDown = HostConnectionState.unreachable(TrailClientError(code: .daemonUnavailable, message: "Sample"))

    /// A sample Mac's connection changes, and its devices with it.
    private func setHostState(_ hostID: String, _ state: HostConnectionState) {
        update(host: hostID) { $0.state = state }
        for index in devices.indices where devices[index].id.hostID == hostID {
            devices[index].hostState = state
        }
    }

    /// The first real pairing after sample data: back to the live Macs.
    private func leaveSample() {
        isSample = false
        scenario = nil
        // The sample workspaces and connections have no Mac behind them.
        closeAllWorkspaces()
        connections = [:]
        sampleSetups = [:]
        hosts = []
        devices = []
        selectedDeviceID = nil
        hostsLoaded = false
        followCatalog()
        nearbySearch = .notStarted
        if UserDefaults.standard.bool(forKey: Self.localNetworkAskedKey) { startNearbySearch() }
    }

    /// Debug: out of the scenario shown, back to the paired Macs and what they really say. The app
    /// and the mock are one binary, so this is the way back without reinstalling.
    func leaveScenario() {
        guard isSample else { return }
        pairingTask?.cancel()
        pairing = .searching
        addingMac = false
        showsSettings = false
        debugPresentation = nil
        debugListFilter = DebugListFilter()
        detachedDeviceIDs = []
        stopUsingRequest = nil
        leaveSample()
    }

    /// Debug: the Mac allows the sample pairing.
    func confirmPairingOnMac() {
        apply(.pairingPaired)
    }

    private func setSelected(_ change: (inout RemoteDevice) -> Void) {
        guard let selectedDeviceID else { return }
        update(selectedDeviceID, change)
    }

    /// Selects a sample physical device and changes what the Mac knows of it; the list keeps the
    /// Desktop's bands.
    private func selectPhysical(_ id: String, _ change: (inout RemoteDevice.Physical) -> Void = { _ in }) {
        selectedDeviceID = Self.sampleID(id)
        setSelected { device in
            guard var physical = device.physical else { return }
            change(&physical)
            device.physical = physical
        }
        devices = Self.banded(devices)
    }

    private static let sampleHostID = "mac-1"
    private static let sampleOtherHostID = "mac-2"

    private static func sampleID(_ id: String, host: String = sampleHostID) -> HostedDeviceID {
        HostedDeviceID(hostID: host, deviceID: id)
    }

    private static let sampleDevices: [RemoteDevice] = [
        RemoteDevice(id: sampleID("ios-17pro"), name: "iPhone 17 Pro", platform: .ios, family: .phone,
                     version: "27.2", state: .started),
        RemoteDevice(id: sampleID("ios-duo"), name: "iPhone Duo", platform: .ios, family: .foldable,
                     version: "27.2", state: .started),
        RemoteDevice(id: sampleID("ios-ipad"), name: "iPad Pro 13-inch (M5)", platform: .ios, family: .tablet,
                     version: "27.2", state: .stopped),
        RemoteDevice(id: sampleID("android-36"), name: "Pixel 9", platform: .android, family: .phone,
                     version: "16", state: .started),
        RemoteDevice(id: sampleID("android-fold"), name: "Pixel Fold", platform: .android, family: .foldable,
                     version: "16", state: .stopped),
        RemoteDevice(id: sampleID("ios-16e"), name: "iPhone 16e", platform: .ios, family: .phone,
                     version: "26.2", state: .unavailable),
        // Physical devices: one on the cable, one over Wi-Fi, one the Mac no longer reaches.
        RemoteDevice(id: sampleID("phys-moto"), name: "moto g54 5G", platform: .android, family: .phone,
                     version: "15", state: .started,
                     physical: RemoteDevice.Physical(wirelessSetUp: false)),
        RemoteDevice(id: sampleID("phys-iphone"), name: "iPhone 16 Pro", platform: .ios, family: .phone,
                     version: "26.4", state: .started,
                     physical: RemoteDevice.Physical(transports: [.network], activeTransport: .network)),
        RemoteDevice(id: sampleID("phys-galaxy"), name: "Galaxy S24", platform: .android, family: .phone,
                     version: "14", state: .unavailable,
                     physical: RemoteDevice.Physical(
                         transports: [], activeTransport: nil, lastTransport: .usb, isConnected: false,
                         diagnosticCode: "device_disconnected"
                     )),
    ]

    /// The second sample Mac's devices.
    private static let sampleOtherDevices: [RemoteDevice] = [
        RemoteDevice(id: sampleID("ios-16", host: sampleOtherHostID), name: "iPhone 16", platform: .ios,
                     family: .phone, version: "26.2", state: .started),
        RemoteDevice(id: sampleID("ios-mini", host: sampleOtherHostID), name: "iPad mini (A17 Pro)", platform: .ios,
                     family: .tablet, version: "26.2", state: .stopped),
        RemoteDevice(id: sampleID("android-35", host: sampleOtherHostID), name: "Pixel 8", platform: .android,
                     family: .phone, version: "15", state: .started),
    ]

    /// A long list, mixed platforms and states, to see the list scroll.
    private static let manyDevices: [RemoteDevice] = {
        let states: [RemoteDevice.State] = [.started, .stopped, .started, .starting, .stopped, .unavailable]
        let families: [DeviceFamily] = [.phone, .phone, .tablet]
        return (1...25).map { number in
            let isAndroid = number % 3 == 0
            return RemoteDevice(
                id: sampleID("many-\(number)"),
                name: isAndroid ? "Pixel \(number)" : "iPhone \(number + 10)",
                platform: isAndroid ? .android : .ios,
                family: families[number % families.count],
                version: isAndroid ? "\(14 + number % 3)" : "26.\(number % 5)",
                state: states[number % states.count]
            )
        }
    }()
    #endif
}
