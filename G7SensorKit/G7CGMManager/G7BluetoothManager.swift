//
//  G7BluetoothManager.swift
//  CGMBLEKit
//
//  Created by Pete Schwamb on 11/11/22.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//
//  Active-peripheral tracking, the powered-on recheck and central recreation
//  are derived from DexKit by Erik Tolboom
//  (https://github.com/nightscout/DexKit).
//

import CoreBluetooth
import Foundation
import os.log


enum PeripheralConnectionCommand {
    case connect
    /// Connect to learn which sensor this is; spaced out unless another app has just connected to it.
    case identify
    case makeActive
    case ignore
}

protocol G7BluetoothManagerDelegate: AnyObject {
    /// A signal-strength reading for a connected peripheral, requested with `readRSSI()`.
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReadRSSI rssi: NSNumber, error: Error?)


    /**
     Tells the delegate that the bluetooth manager has finished connecting to and discovering all required services of its peripheral

     - parameter manager: The bluetooth manager
     - parameter peripheralManager: The peripheral manager
     - parameter error:   An error describing why bluetooth setup failed

     - returns: True if scanning should stop
     */
    func bluetoothManager(_ manager: G7BluetoothManager, readied peripheralManager: G7PeripheralManager) -> Bool

    /**
     Tells the delegate that the bluetooth manager encountered an error while connecting to and discovering required services of a peripheral

     - parameter manager: The bluetooth manager
     - parameter peripheralManager: The peripheral manager
     - parameter error:   An error describing why bluetooth setup failed
     */
    func bluetoothManager(_ manager: G7BluetoothManager, readyingFailed peripheralManager: G7PeripheralManager, with error: Error)

    /**
     Asks the delegate if the discovered or restored peripheral is active or should be connected to

     - parameter manager:    The bluetooth manager
     - parameter peripheral: The found peripheral

     - returns: PeripheralConnectionCommand indicating what should be done with this peripheral
     */
    func bluetoothManager(_ manager: G7BluetoothManager, shouldConnectPeripheral peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) -> PeripheralConnectionCommand

    /**
     Asks the delegate whether peripherals restored by CoreBluetooth's state
     restoration should be adopted.

     A session says yes: that is how it resumes its own sensor after a relaunch.
     A pairing run says no, because a stale restored peripheral would be treated
     as a candidate and crowd out the sensor actually being paired.
     */
    func bluetoothManagerShouldAcceptRestoredPeripherals(_ manager: G7BluetoothManager) -> Bool

    /// Informs the delegate that the bluetooth manager received new data in the control characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - peripheralManager: The peripheral manager
    ///   - response: The data received on the control characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReceiveControlResponse response: Data)

    /// Informs the delegate that the bluetooth manager received new data in the backfill characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - response: The data received on the backfill characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, didReceiveBackfillResponse response: Data)

    /// Informs the delegate that the bluetooth manager received new data in the authentication characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - peripheralManager: The peripheral manager
    ///   - response: The data received on the authentication characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReceiveAuthenticationResponse response: Data)

    /// Informs the delegate that the bluetooth manager started or stopped scanning
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    func bluetoothManagerScanningStatusDidChange(_ manager: G7BluetoothManager)

    /// Informs the delegate that a peripheral disconnected
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    func peripheralDidDisconnect(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, wasRemoteDisconnect: Bool)

    /// One line for the host's device log (OmnipodKit's omnipodLogDeviceEvent shape).
    func bluetoothManager(_ manager: G7BluetoothManager, logEvent line: String)

    /// Whether a connection could be authenticated (direct: a pairing code or stored key;
    /// eavesdropping: always).
    func bluetoothManagerCanAuthenticate(_ manager: G7BluetoothManager) -> Bool

    /// A peripheral was adopted as the sensor (nil when one was let go of).
    func bluetoothManager(_ manager: G7BluetoothManager, didAdoptPeripheral identifier: UUID?)

    /// `needsCodeForSensor` or `isSearchingForSensor` changed.
    func bluetoothManagerStatusDidChange(_ manager: G7BluetoothManager)

    /// Characteristics to subscribe to straight from the connect callback, before the queued setup runs.
    func bluetoothManagerEarlySubscriptions(_ manager: G7BluetoothManager) -> [CGMServiceCharacteristicUUID]
}

extension G7BluetoothManagerDelegate {
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReadRSSI rssi: NSNumber, error: Error?) {}
    func bluetoothManager(_ manager: G7BluetoothManager, logEvent line: String) {}
    func bluetoothManagerCanAuthenticate(_ manager: G7BluetoothManager) -> Bool { true }
    func bluetoothManager(_ manager: G7BluetoothManager, didAdoptPeripheral identifier: UUID?) {}
    func bluetoothManagerStatusDidChange(_ manager: G7BluetoothManager) {}
    func bluetoothManagerEarlySubscriptions(_ manager: G7BluetoothManager) -> [CGMServiceCharacteristicUUID] { [] }
}

/// performExpiringActivity, once-only: `onEnd` runs when `wait` elapses, when the system ends the
/// hold, or when the returned release closure is called — whichever first, exactly once.
@discardableResult
func holdProcess(reason: String, upTo wait: TimeInterval, onEnd: @escaping (_ systemEnded: Bool) -> Void = { _ in }) -> () -> Void {
    let gate = DispatchSemaphore(value: 0)
    let once = NSLock(); var done = false
    let end: (Bool) -> Void = { s in once.lock(); let first = !done; done = true; once.unlock(); if first { onEnd(s) } }
    DispatchQueue.global(qos: .userInitiated).async {
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            if expired { end(true); gate.signal(); return }
            _ = gate.wait(timeout: .now() + wait); end(false)
        }
    }
    return { gate.signal() }
}

/// Takes over acquisition where a platform cannot use the stock steps (watchOS: the app sleeps
/// between readings and its scanning is rationed). Called on the manager's queue.
protocol G7AcquisitionArm: AnyObject {
    /// In place of the stock retrieve-or-scan.
    func scan()
    /// In place of the stock connect to an adopted sensor.
    func found(_ peripheral: CBPeripheral)
    func connected(_ peripheral: CBPeripheral)
    /// True when the arm owns what happens next; false runs the stock rescan.
    func disconnected(_ peripheral: CBPeripheral, error: Error?) -> Bool
    func failedToConnect(_ peripheral: CBPeripheral, error: Error?) -> Bool
    func radioDown()
    /// A peripheral handed back by state restoration, after the stock adoption.
    func restored(_ peripheral: CBPeripheral)
    /// A reading's own sensor timestamp.
    func noteReading(at timestamp: Date)
    /// The session let go of its sensor (a new sensor, or a forget): drop everything about the old one,
    /// including a request or hold still out for it.
    func sensorForgotten()
}

/// C-216-B / W-7a: point-in-time BLE diagnostics snapshot for build-216 heartbeat consumers.
///
/// **Diagnostic significance:** `activePeripheralStateRaw == 1` (`CBPeripheralState.connecting`)
/// together with `connectPendingAgeS == nil` is the "unwatched pending connect" fingerprint — a
/// `.connecting` peripheral that did NOT arise from a `connectIfNotInFlight` we issued (no
/// `bindingState.connectIssuedAt`), e.g. a CB-restored or discovery-mode connect the C-212-1
/// connect-attempt watchdog (`scheduleConnectTimeout`) is not watching, and so cannot time out on
/// its own. Build-216 heartbeat consumers key on this combination.
public struct G7BLEDiagnosticsSnapshot {
    public let centralStateRaw: Int           // CBManagerState.rawValue
    public let isScanning: Bool
    public let activePeripheralStateRaw: Int? // CBPeripheralState.rawValue; nil when no active peripheral
    public let connectPendingAgeS: Int?       // seconds since bindingState.connectIssuedAt; nil when none pending
    public let secondsSinceLastDiscover: Int? // nil if no didDiscover yet this process
    public let lastDiscoverRSSI: Int?         // nil if none yet
}


class G7BluetoothManager: NSObject {

    weak var delegate: G7BluetoothManagerDelegate?

    private let log = OSLog(category: "G7BluetoothManager")

    /// Isolated to `managerQueue`
    var centralManager: CBCentralManager! = nil

    /// Whether the radio is usable: off, unauthorized, or on. Readable from
    /// any queue; changes are announced through
    /// `bluetoothManagerScanningStatusDidChange`.
    var centralState: CBManagerState {
        centralManager?.state ?? .unknown
    }

    /// Isolated to `managerQueue`
    var activePeripheral: CBPeripheral? {
        get {
            return activePeripheralManager?.peripheral
        }
    }

    /// Isolated to `managerQueue`
    var managedPeripherals: [UUID:G7PeripheralManager] = [:]

    /// The platform's acquisition arm, or nil for the stock steps. Set once in init, before the
    /// central can call back.
    private(set) var acquisitionArm: G7AcquisitionArm?

    private let lockedNeedsCodeForSensor = Locked<String?>(nil)
    private let lockedIsSearchingForSensor = Locked(false)

    /// The sensor a direct connection would reach without a pairing code or key; nil once one exists.
    var needsCodeForSensor: String? { lockedNeedsCodeForSensor.value }

    /// Scanning for a sensor this controller has never connected to.
    var isSearchingForSensor: Bool { lockedIsSearchingForSensor.value }

    func setNeedsCodeForSensor(_ name: String?) {
        guard lockedNeedsCodeForSensor.value != name else { return }
        lockedNeedsCodeForSensor.value = name
        delegate?.bluetoothManagerStatusDidChange(self)
    }

    func setIsSearchingForSensor(_ searching: Bool) {
        guard lockedIsSearchingForSensor.value != searching else { return }
        lockedIsSearchingForSensor.value = searching
        delegate?.bluetoothManagerStatusDidChange(self)
    }

    var activePeripheralIdentifier: UUID? {
        get {
            return lockedPeripheralIdentifier.value
        }
    }
    private let lockedPeripheralIdentifier: Locked<UUID?> = Locked(nil)

    /// Targets a known peripheral directly, so a relaunch can retrieve it by
    /// identifier instead of waiting for its next advertisement. Passing nil
    /// reopens the search to any sensor in range.
    func setActivePeripheralIdentifier(_ identifier: UUID?) {
        lockedPeripheralIdentifier.value = identifier
    }

    /// Isolated to `managerQueue`
    var activePeripheralManager: G7PeripheralManager? {
        didSet {
            oldValue?.delegate = nil
            lockedPeripheralIdentifier.value = activePeripheralManager?.peripheral.identifier
            let identifier = activePeripheralManager?.peripheral.identifier
            if identifier != oldValue?.peripheral.identifier, !suppressAdoptNotification {
                delegate?.bluetoothManager(self, didAdoptPeripheral: identifier)
            }
        }
    }

    /// C-216-A: wall-clock of the most recent `didDiscover` (any peripheral, bound or not), for the
    /// `rssi_age_s=` staleness stamp on `attach_path`/`connect_timeout` telemetry. Isolated to
    /// `managerQueue` (written only from `centralManager(_:didDiscover:...)`, which already
    /// dispatch-preconditions onto it).
    private var lastDiscoverAt: Date?
    /// C-216-A: RSSI from that same most recent `didDiscover`. Isolated to `managerQueue` alongside
    /// `lastDiscoverAt` — always written/read together.
    private var lastDiscoverRSSI: Int?

    /// C-207-2: `true` once a real-time glucose message has been parsed on the current connection.
    /// Reset to `false` when a connect is issued (`connectIfNotInFlight`); set to `true` by
    /// `noteGlucoseReceived()`. A disconnect with this still `false` means the transmitter dropped
    /// *before* delivering an EGV (pre-auth / pre-EGV), so the stock rescan after a link ended does
    /// not wait the 2s post-EGV shutdown grace. Isolated to `managerQueue`.
    var receivedGlucoseSinceConnect: Bool = false

    /// C-210-6/7: the binding-scoped BLE recovery state, reset atomically on every binding change
    /// (`forgetPeripheral`, and a `.makeActive` re-bind to a new peripheral). Consolidated into one
    /// object — rather than separate fields cleared at each transition site — so "no stale
    /// stall/throttle/connection state across a sensor swap or restore" is structural, not a
    /// per-transition checklist (review round 2: A/B/C/D/H were all missed transitions). NOTE:
    /// `receivedGlucoseSinceConnect` is intentionally NOT in here — it is connection-scoped (reset on
    /// every connect issue), not binding-scoped; it is reset alongside this struct in
    /// `forgetPeripheral` for completeness. managerQueue-isolated.
    private struct BindingBLEState {
        /// C-212-1: wall-clock the active binding's current connect attempt was issued while it is
        /// still `.connecting`. Set on connect issue (or on C-216-W7 watchdog adoption of a
        /// restored/externally-created in-flight attempt); thereafter owned by the connect watchdog
        /// (`scheduleConnectTimeout`), which clears it once the attempt resolves on a `.connected` tick.
        /// Also cleared by an explicit `disconnect()` and by binding resets. Deliberately NOT cleared by
        /// didConnect/didDisconnect/didFailToConnect — a belated callback from a cancelled attempt would
        /// otherwise disarm a newer attempt's watchdog (review). Drives the connect-attempt timeout that
        /// breaks a wedged `.connecting` peripheral (`connect()` has no timeout). Active binding only.
        var connectIssuedAt: Date?
        /// Sliding window of issued-connect timestamps for the reconnect-storm throttle (C-210-7).
        var recentConnectIssueTimes: [Date] = []
        /// True while a drain-time gated-connect retry is queued, so repeated gating doesn't stack.
        var gatedRetryScheduled = false
        /// C-217 Task 2: consecutive `.connecting` watchdog ticks for the current connect attempt.
        /// Reset to 0 on every fresh connect issue (`connectIssuedAt` assignment). Tick 1 runs the
        /// legacy cancel-and-reschedule path; tick ≥2 with escalation enabled triggers central re-init.
        var connectWedgeTicks: Int = 0
        /// True once `connect_wedge_persistent` has been emitted for the current wedge episode.
        var wedgePersistentEmitted = false
    }
    private var bindingState = BindingBLEState()
    /// Monotonic id bumped on every binding reset, captured by the delayed-retry closure so a stale
    /// closure from a prior binding no-ops instead of clearing the NEW binding's retry flag (review B).
    private var bindingGeneration = 0

    /// C-216-W7: pending discovery-mode connects (unbound, or restored while unbound), keyed by
    /// peripheral id — the population C-212-1 deliberately left unwatched (accepted limitation E).
    /// Build-215 forensics (06-30 gap entry) measured that hole at a ≥2 h silent wedge: an unbound
    /// connect that never completes suppresses didDiscover re-delivery (allowDuplicates=false scan)
    /// and every telemetry-emitting path, recoverable only by process relaunch. Markers are set at
    /// connect-issue/adopt and cleared ONLY by the discovery watchdog when it observes a settled
    /// state — mirroring `connectIssuedAt`'s no-callback-clears invariant so a belated callback
    /// cannot disarm a newer attempt's chain. Deliberately NOT binding-scoped (not in
    /// `BindingBLEState`): discovery attempts are binding-independent and their cleanup must survive
    /// binding resets. managerQueue-isolated.
    private var pendingDiscoveryConnects: [UUID: Date] = [:]

    /// C-217 Task 4: wall-clock of the most recent `reinitCentral` call — 120 s anti-loop guard so a
    /// persistent wedge cannot churn central managers. managerQueue-isolated.
    private var lastCentralReinitAt: Date?

    private static let connectGateWindow: TimeInterval = 300 // 5 min
    /// Normal cadence is ~1 connect / 5-min reading; allow a few recovery retries, gate true storms
    /// (the 208/209 soak saw up to 16 did_connect in a 5-min window).
    private static let connectGateMaxPerWindow = 8
    /// C-212-1: a connect attempt that never reaches `.connected` (and never fails) wedges the
    /// peripheral in `.connecting` forever — `connect()` has no timeout — and every later
    /// connectIfNotInFlight is skipped as in_flight (the build-211 multi-hour stall).
    /// TRIO-101: the G7 sensor only wakes and advertises every 300 s, so a healthy pending connect
    /// legitimately sits in `.connecting` for up to one full sensor period. The timeout must therefore
    /// exceed that period: 300 s + a 30 s margin. The old 60 s value (justified as "under the 5-min
    /// cadence") fired on every healthy pending connect and, when it fired late at the instant the
    /// sensor's didConnect woke a suspended app, cancelled the live link (build 236 field data).
    static let connectAttemptTimeout: TimeInterval = 330
    /// TRIO-101: a watchdog tick this much later than its intended deadline means the process was
    /// very likely suspended and has just been woken (often by this very connection completing).
    static let connectWatchdogLateTickThreshold: TimeInterval = 10
    /// TRIO-101: delay of the single re-check that follows a deferred late tick.
    static let connectWatchdogRecheckDelay: TimeInterval = 3

    /// TRIO-101: what a connect-watchdog tick should do.
    enum ConnectWatchdogAction: Equatable {
        case deferRecheck, cancelAndRewatch, escalate, rewatch, reissue, settled
    }

    /// TRIO-101: pure decision shared by the bound (C-212-1) and discovery (C-216-W7) watchdogs.
    /// A `.connecting` tick that is late (> threshold) and not already a re-check is deferred rather
    /// than cancelled; the re-check (`alreadyDeferred`) never defers again.
    static func connectWatchdogAction(
        state: CBPeripheralState,
        lateness: TimeInterval,
        alreadyDeferred: Bool,
        wedgeTicksAfterThisTick: Int,
        escalationEnabled: Bool
    ) -> ConnectWatchdogAction {
        switch state {
        case .connecting:
            if lateness > connectWatchdogLateTickThreshold, !alreadyDeferred { return .deferRecheck }
            if wedgeTicksAfterThisTick >= 2, escalationEnabled { return .escalate }
            return .cancelAndRewatch
        case .disconnecting:
            return .rewatch
        case .disconnected:
            return .reissue
        case .connected:
            return .settled
        @unknown default:
            return .settled
        }
    }
    /// C-217 Task 4: minimum interval between `reinitCentral` calls — prevents a re-init loop when
    /// the wedge persists across central swaps.
    private static let centralReinitMinInterval: TimeInterval = 120

    /// Called on `managerQueue` when a real-time EGV is parsed: marks this connection as having
    /// delivered glucose (feeds telemetry only).
    func noteGlucoseReceived() {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        receivedGlucoseSinceConnect = true
    }

    /// Set while `reinitCentral` drops the peripheral manager, so the delegate is not told the sensor
    /// was let go of (a watch's stored binding would be erased by it). Isolated to `managerQueue`.
    private var suppressAdoptNotification = false

    // MARK: - Synchronization

    let managerQueue = DispatchQueue(label: "com.loudnate.CGMBLEKit.bluetoothManagerQueue", qos: .unspecified)

    /// Whether a `.poweredOn` recheck is already pending. Confined to `managerQueue`.
    private var poweredOnRecheckScheduled = false

    /// Consecutive rechecks that still saw a non-`.poweredOn` state, and how
    /// often we have rebuilt the central because of it. Confined to `managerQueue`.
    private var poweredOnRecheckCount = 0
    private var centralRecreationCount = 0

    /// How long to tolerate a stuck state before rebuilding the central.
    private static let poweredOnRecheckInterval: TimeInterval = 3
    private static let poweredOnRechecksBeforeRecreating = 10
    private static let maximumCentralRecreations = 5

    /// Keeps the app running from link-up until the rescan after it has run. Confined to `managerQueue`.
    private var releaseLinkHold: (() -> Void)?

    /// A scan finds an unidentified sensor whenever no other app holds it, so identify links from a
    /// scan are spaced out; one on a peer-connected event goes straight away. Confined to `managerQueue`.
    static let identifyConnectInterval: TimeInterval = 5 * 60
    private var lastIdentifyConnect: [UUID: Date] = [:]

    /// Restored before Bluetooth is on, when a connect would be dropped. Confined to `managerQueue`.
    private var restoredPeripherals: [CBPeripheral] = []

    /// TRIO-148: arm only. Restored, already-connected peripherals the arm saw before poweredOn, where
    /// its `restored()` defers; re-delivered to the arm at poweredOn. Confined to `managerQueue`.
    private var armDeferredRestoredPeripherals: [CBPeripheral] = []

    /// There is exactly one of these per session, and a pairing run borrows
    /// it rather than building a second: only one central per app may claim
    /// the restore identifier, and sharing the central is what lets the
    /// session adopt the connection pairing just authenticated instead of
    /// dropping it and waiting for the sensor's next advertisement.
    /// The state-restoration identifier, one per central: the session's, or the standby's that
    /// follows a next sensor alongside it.
    let restoreIdentifier: String
    static let sessionRestoreIdentifier = "com.loudnate.CGMBLEKit"

    override convenience init() {
        self.init(restoreIdentifier: G7BluetoothManager.sessionRestoreIdentifier)
    }

    init(restoreIdentifier: String) {
        self.restoreIdentifier = restoreIdentifier
        super.init()

        managerQueue.sync {
            #if os(watchOS)
            let enabled = G7BackgroundHints.isWatchAcquisitionArmEnabled
            self.acquisitionArm = enabled ? G7WatchAcquisition(manager: self) : nil
            emitG7Telemetry("watch_acquisition_mode", "arm=\(enabled ? "upstream" : "stock")")
            #else
            self.acquisitionArm = nil
            #endif
            self.centralManager = self.makeCentralManager(queue: self.managerQueue)
        }
    }

    /// Factory seam so tests can substitute a central manager without the state
    /// restoration option, which raises an exception outside an app with the
    /// bluetooth-central background mode.
    func makeCentralManager(queue: DispatchQueue) -> CBCentralManager {
        return CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
    }

    // MARK: - Actions

    // Fire-and-forget onto the manager queue, which keeps callers' order: a synchronous hop from
    // the main thread can wait behind a multi-second handshake and trip the system watchdog.
    func scanForPeripheral() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.async {
            self.managerQueue_scanForPeripheral()
        }
    }

    /// A wake, or a host's nudge: when the active sensor has neither a link nor a connect standing, put
    /// acquisition right. Never touches a link that is up or a connect that is pending, so it cannot
    /// take the sensor from another display.
    func ensureConnectionActiveOrPending() {
        managerQueue.async {
            guard self.delegate != nil, self.centralManager.state == .poweredOn,
                  let peripheral = self.activePeripheral, peripheral.state == .disconnected else { return }
            emitG7Telemetry("ensure_connection", "peripheral=\(peripheral.identifier.uuidString)")
            self.managerQueue_scanForPeripheral()
        }
    }

    func forgetPeripheral() {
        managerQueue.async {
            self.activePeripheralManager = nil
            self.acquisitionArm?.sensorForgotten()
            // C-210-6/7 (review A/B/C/D): binding reset. Reset binding-scoped recovery state in one
            // shot and bump the generation so any in-flight delayed retry from the prior binding no-ops;
            // drop stale managed peripherals so their late disconnect callbacks can't touch the new
            // binding's connection state. Reached via scanForNewSensor (sensor swap / EOS /
            // session-end) and pairing teardown, NOT from a normal disconnect().
            self.bindingState = BindingBLEState()
            self.bindingGeneration += 1
            self.managedPeripherals.removeAll()
            self.receivedGlucoseSinceConnect = false
        }
    }

    /// C-217 Task 4 (C-210-8): public entry for host-driven central re-init (e.g. watch adapter
    /// episode classifier). Async onto `managerQueue`; safe from any queue except `managerQueue`.
    public func requestCentralReinit(reason: String) {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))
        managerQueue.async {
            self.reinitCentral(reason: reason)
        }
    }

    func stopScanning() {
        managerQueue.async {
            self.managerQueue_stopScanning()
        }
    }

    func managerQueue_stopScanning() {
        if centralManager.isScanning {
            log.default("Stopping scan")
            centralManager.stopScan()
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }
    }

    func disconnect() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))
        managerQueue.async { self.managerQueue_disconnect() }
    }

    private func managerQueue_disconnect() {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        if centralManager.isScanning {
            log.default("Stopping scan on disconnect")
            centralManager.stopScan()
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }

        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        // C-212-1 (review): an explicit disconnect is a stop — disarm the connect watchdog so it
        // can't reissue a connect the caller intended to stop.
        bindingState.connectIssuedAt = nil
    }

    /// A reading's own sensor timestamp, for the acquisition arm: each glucose message, and the
    /// saved last reading at launch.
    func noteReading(at readingTimestamp: Date) {
        guard let arm = acquisitionArm else { return }
        managerQueue.async { arm.noteReading(at: readingTimestamp) }
    }

    /// Makes `peripheralManager` the active peripheral, keeping its connection,
    /// and drops every other managed peripheral. This is the hand-off at the
    /// end of pairing: the candidate that authenticated becomes the session's
    /// sensor without a disconnect in between.
    func adoptAsActive(_ peripheralManager: G7PeripheralManager) {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.sync {
            managerQueue_stopScanning()

            for (identifier, other) in managedPeripherals where other !== peripheralManager {
                centralManager.cancelPeripheralConnection(other.peripheral)
                managedPeripherals.removeValue(forKey: identifier)
            }

            if activePeripheralManager !== peripheralManager {
                activePeripheralManager = peripheralManager
                // Pairing candidates' connect attempts must not rate-gate the first reconnect after adoption.
                bindingState.recentConnectIssueTimes = []
            }
            peripheralManager.delegate = self
            peripheralManager.reclaimPeripheral()
            managedPeripherals[peripheralManager.peripheral.identifier] = peripheralManager
        }
    }

    /// Cancels every managed peripheral's connection, not just the active one.
    /// The pairing run needs this: its candidates are never made active (there
    /// is no sensor ID yet), so `disconnect()` would leave them connected.
    func disconnectAll() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.sync {
            managerQueue_stopScanning()

            for peripheralManager in managedPeripherals.values {
                centralManager.cancelPeripheralConnection(peripheralManager.peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent, for peripheral: CBPeripheral) {
        managerQueue.async {
            emitG7Telemetry(
                "connection_event",
                "event=\(event.rawValue) peripheral=\(peripheral.identifier.uuidString) bound=\(self.activePeripheralIdentifier != nil)"
            )
            if self.activePeripheralIdentifier == nil {
                // Our own link ending fires peerDisconnected; reconnecting on it kept an unidentified sensor busy.
                guard event == .peerConnected, peripheral.state == .disconnected else { return }
                self.log.default("Discovered peripheral from connectionEventDidOccur %{public}@", peripheral.identifier.uuidString)
                self.handleDiscoveredPeripheral(peripheral, peerConnected: true)
            } else if event == .peerConnected, peripheral.identifier == self.activePeripheralIdentifier,
                      peripheral.state == .disconnected {
                self.reconnectLog("Connecting on peer-connected event")
                self.handleDiscoveredPeripheral(peripheral)
            }
        }
    }

    private func managerQueue_scanForPeripheral() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        // `didDisconnectPeripheral` always rescans, which keeps us alive for a
        // couple of seconds past release. A pairing run that has finished must
        // not start scanning again in that window: the sensor it just paired
        // admits one display, and the session manager is claiming it.
        guard delegate != nil else {
            log.default("Not scanning: no delegate")
            return
        }

        guard centralManager.state == .poweredOn else {
            schedulePoweredOnRecheck()
            return
        }

        poweredOnRecheckCount = 0

        let currentState = activePeripheral?.state ?? .disconnected
        guard currentState != .connected else {
            log.default("Not scanning: active peripheral is connected")
            return
        }

        if let arm = acquisitionArm {
            arm.scan()
            return
        }

        if let peripheralID = activePeripheralIdentifier, let peripheral = centralManager.retrievePeripherals(withIdentifiers: [peripheralID]).first {
            log.default("Retrieved peripheral %{public}@", peripheral.identifier.uuidString)
            emitG7Telemetry("attach_path", "path=stored_id peripheral=\(peripheral.identifier.uuidString) \(rssiTelemetrySuffix())")
            handleDiscoveredPeripheral(peripheral)
        } else {
            emitG7Telemetry("attach_path", "path=miss has_identifier=\(activePeripheralIdentifier != nil) \(rssiTelemetrySuffix())")
            if let peripheralID = activePeripheralIdentifier {
                log.default("Could not retrieve peripheral %{public}@; active peripheral %{public}@", peripheralID.uuidString, activePeripheral?.identifier.uuidString ?? "none")
            }
            for peripheral in centralManager.retrieveConnectedPeripherals(withServices: [
                SensorServiceUUID.advertisement.cbUUID,
                SensorServiceUUID.cgmService.cbUUID
            ]) {
                log.default("Found system-connected peripheral: %{public}@", peripheral.identifier.uuidString)
                emitG7Telemetry("attach_path", "path=connected_peripherals peripheral=\(peripheral.identifier.uuidString) \(rssiTelemetrySuffix())")
                handleDiscoveredPeripheral(peripheral)
            }
        }

        if activePeripheral == nil {
            log.default("Scanning for peripherals and listening for connection events")

            centralManager.registerForConnectionEvents(options: [CBConnectionEventMatchingOption.serviceUUIDs: [
                SensorServiceUUID.advertisement.cbUUID,
                SensorServiceUUID.cgmService.cbUUID
            ]])

            emitG7Telemetry("attach_path", "path=scan \(rssiTelemetrySuffix())")
            centralManager.scanForPeripherals(withServices: [
                    SensorServiceUUID.advertisement.cbUUID
                ],
                options: nil
            )
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }
    }

    /**

     Persistent connections don't seem to work with the transmitter shutoff: The OS won't re-wake the
     app unless it's scanning.

     The sleep gives the transmitter time to shut down, but keeps the app running.

     */
    /// CoreBluetooth lies about its state at creation: a central built while
    /// another is being torn down can report `.unknown` or even `.unsupported`
    /// and then never send a corrective `didUpdateState`, leaving the manager
    /// permanently convinced Bluetooth is unavailable. Poll our way out, and
    /// rebuild the central if the state stays stuck.
    private func schedulePoweredOnRecheck() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard !poweredOnRecheckScheduled, delegate != nil else {
            return
        }
        poweredOnRecheckScheduled = true

        managerQueue.asyncAfter(deadline: .now() + G7BluetoothManager.poweredOnRecheckInterval) { [weak self] in
            guard let self = self else { return }
            self.poweredOnRecheckScheduled = false

            guard self.delegate != nil else {
                return
            }
            guard self.centralManager.state != .poweredOn else {
                self.poweredOnRecheckCount = 0
                self.managerQueue_scanForPeripheral()
                return
            }

            self.poweredOnRecheckCount += 1
            self.log.default(
                "Bluetooth still %{public}@ after %{public}d rechecks",
                String(describing: self.centralManager.state.rawValue),
                self.poweredOnRecheckCount
            )

            let isStuckState = self.centralManager.state == .unknown || self.centralManager.state == .unsupported
            if isStuckState,
               self.poweredOnRecheckCount >= G7BluetoothManager.poweredOnRechecksBeforeRecreating,
               self.centralRecreationCount < G7BluetoothManager.maximumCentralRecreations,
               self.managedPeripherals.isEmpty
            {
                self.log.error("Recreating central manager stuck at %{public}@", String(describing: self.centralManager.state.rawValue))
                self.centralRecreationCount += 1
                self.poweredOnRecheckCount = 0
                self.centralManager.delegate = nil
                self.centralManager = self.makeCentralManager(queue: self.managerQueue)
            }

            self.schedulePoweredOnRecheck()
        }
    }

    /// To both the system log and the host's device log, so field reports show it.
    private func reconnectLog(_ line: String) {
        log.default("%{public}@", line)
        delegate?.bluetoothManager(self, logEvent: line)
    }

    enum RestoredConnectedResume: Equatable {
        case none
        case resumeNow
        case deferToPoweredOn
    }

    /// TRIO-101/TRIO-111: how a restored peripheral must be resumed by hand. CoreBluetooth does not
    /// re-deliver `didConnect` for a link that was already up when it restored the app, and
    /// didConnect only readies the link (starts auth) once the central is poweredOn. Only watchOS,
    /// the active binding and `.connected` qualify. Stock: resume now if poweredOn, else at
    /// poweredOn. Arm on: the arm's `restored()` already synthesizes didConnect when poweredOn
    /// (do not double it); before poweredOn it does not, so defer to poweredOn. That arm deferral is
    /// resumed through the arm from `managerQueue_handleRestoredPeripherals` (TRIO-148).
    static func restoredConnectedResume(isWatchOS: Bool, armActive: Bool, isActivePeripheral: Bool, state: CBPeripheralState, centralPoweredOn: Bool) -> RestoredConnectedResume {
        guard isWatchOS, isActivePeripheral, state == .connected else { return .none }
        if centralPoweredOn {
            return armActive ? .none : .resumeNow
        }
        return .deferToPoweredOn
    }

    /// TRIO-101: whether a restored peripheral is a stale pending connect to cancel. Every relaunch
    /// restores ~8 `.connecting` connects to old, expired sensors that nothing ever cancels. True only
    /// with an active binding, for a peripheral that is not the active one, is `.connecting`, and was
    /// declined by the delegate (so neither managed nor pending discovery: adopted peripherals, i.e.
    /// the active sensor and a new sensor being paired or discovered, are always one or the other).
    /// Never cancels a connect we still want.
    static func shouldCancelStaleRestoredConnect(hasActiveBinding: Bool, isActivePeripheral: Bool, state: CBPeripheralState, isManaged: Bool, isPendingDiscovery: Bool) -> Bool {
        return hasActiveBinding && !isActivePeripheral && state == .connecting && !isManaged && !isPendingDiscovery
    }

    /// Stock path only (no arm).
    private func resumeAfterLinkEnded(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        emitG7Telemetry("rescan_scheduled", "delay_s=2 had_glucose=\(receivedGlucoseSinceConnect) mode=rescan")
        reconnectLog("Rescanning after a 2 s sleep")
        holdLink(reason: "G7 reconnect", upTo: 10)
        managerQueue.asyncAfter(deadline: .now() + 2) {
            self.managerQueue_scanForPeripheral()
            self.releaseLinkHold?()
            self.releaseLinkHold = nil
        }
    }

    private func holdLink(reason: String, upTo wait: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        releaseLinkHold?()
        releaseLinkHold = holdProcess(reason: reason, upTo: wait) { [weak self] systemEnded in
            if systemEnded {
                self?.reconnectLog("System ended the hold for \(reason)")
            }
        }
    }

    /// C-216-A: shared `last_rssi=`/`rssi_age_s=` suffix for the `attach_path` and `connect_timeout`
    /// emits, so the sentinel values (127 = BT-spec "RSSI not available", -1 = "no discover yet")
    /// are defined in exactly one place rather than repeated at each call site.
    /// managerQueue-isolated (reads `lastDiscoverAt`/`lastDiscoverRSSI`).
    private func rssiTelemetrySuffix() -> String {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let rssi = lastDiscoverRSSI ?? 127
        let ageS = lastDiscoverAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
        return "last_rssi=\(rssi) rssi_age_s=\(ageS)"
    }

    /// Issue a CoreBluetooth connect only when the peripheral is not already connecting or
    /// connected. Discovery callbacks fan in from several paths (scan restart, connectionEvent,
    /// willRestoreState, didDiscover); without this guard each can stack a redundant
    /// `connect(peripheral)` on an already-in-flight connection. Skipped calls are recorded so the
    /// dedup is observable in telemetry.
    private func connectIfNotInFlight(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        guard peripheral.state != .connecting, peripheral.state != .connected else {
            emitG7Telemetry(
                "connect_skipped",
                "reason=in_flight peripheral=\(peripheral.identifier.uuidString) state=\(peripheral.state.rawValue)"
            )
            // C-216-W7 (arm-on-adopt): a `.connecting` peripheral this process never issued a connect
            // for — CoreBluetooth restores pending connects across relaunch, and willRestoreState →
            // handleDiscoveredPeripheral lands here — was previously invisible to the C-212-1
            // watchdog (`connectIssuedAt` nil), so the wedge could persist for hours with zero
            // connect_timeout telemetry while also suppressing scans (bound path scans only when
            // activePeripheral == nil). Build-215 06-30 forensics: three consecutive relaunches each
            // skipped the restored attempt as in_flight, followed by a 2 h silent gap. Adopt the
            // attempt into the matching watchdog so it can time out and recover like a native one.
            if peripheral.state == .connecting {
                if peripheral.identifier == activePeripheralIdentifier {
                    if bindingState.connectIssuedAt == nil {
                        bindingState.connectIssuedAt = Date()
                        bindingState.connectWedgeTicks = 0
                        bindingState.wedgePersistentEmitted = false
                        emitG7Telemetry("connect_watchdog_adopted", "scope=bound peripheral=\(peripheral.identifier.uuidString)")
                        scheduleConnectTimeout(peripheral)
                    }
                } else if pendingDiscoveryConnects[peripheral.identifier] == nil {
                    pendingDiscoveryConnects[peripheral.identifier] = Date()
                    emitG7Telemetry("connect_watchdog_adopted", "scope=discovery peripheral=\(peripheral.identifier.uuidString)")
                    scheduleDiscoveryConnectTimeout(peripheral)
                }
            }
            return
        }
        // C-210-7: connect-gate. Throttle reconnect STORMS (208/209 soak saw up to 16 did_connect in a
        // 5-min window) without blocking normal cadence (~1 connect/reading) or a few recovery retries.
        // Slide a 5-min window; beyond the cap, skip + log. Fail-safe: this can only REDUCE connects,
        // never add one — a later discovery / scan / disconnect re-invokes this once the window drains.
        let now = Date()
        bindingState.recentConnectIssueTimes = bindingState.recentConnectIssueTimes.filter { now.timeIntervalSince($0) < Self.connectGateWindow }
        guard bindingState.recentConnectIssueTimes.count < Self.connectGateMaxPerWindow else {
            emitG7Telemetry(
                "connect_gated",
                "reason=rate_limit window_s=\(Int(Self.connectGateWindow)) recent_connects=\(bindingState.recentConnectIssueTimes.count) peripheral=\(peripheral.identifier.uuidString)"
            )
            // review/codex Blocker: a gated connect must NOT leave a bound-but-disconnected peripheral
            // idle (the bound scan path won't scan, and nothing else re-attempts). Queue one drain-time
            // retry on managerQueue so recovery resumes when the window clears.
            scheduleGatedConnectRetry(peripheral)
            return
        }
        bindingState.recentConnectIssueTimes.append(now)
        // C-207-2: a fresh connect attempt opens a new "did this connection deliver an EGV?" window.
        receivedGlucoseSinceConnect = false
        centralManager.connect(peripheral)
        // C-212-1: arm a timeout for the active binding's connect so a wedged `.connecting` attempt
        // (no didConnect / didFailToConnect) can't stall recovery indefinitely. Active binding only.
        if peripheral.identifier == activePeripheralIdentifier {
            bindingState.connectIssuedAt = now
            bindingState.connectWedgeTicks = 0
            bindingState.wedgePersistentEmitted = false
            scheduleConnectTimeout(peripheral)
        } else {
            // C-216-W7: close C-212-1's accepted limitation E — an unbound discovery-mode connect
            // (`.connect` intent, sensorID nil) previously had no watchdog. If it wedged in
            // `.connecting`, nothing could time it out, and the duplicate-filtered scan cannot
            // re-deliver didDiscover for the same peripheral within the scan session — so recovery
            // required a process relaunch (build-215 06-30, second phase of the silent gap).
            pendingDiscoveryConnects[peripheral.identifier] = now
            scheduleDiscoveryConnectTimeout(peripheral)
        }
    }

    /// C-210-7 (review/codex Blocker): queue a single drain-time retry for a gated connect, so a
    /// bound-but-disconnected peripheral isn't left idle until an unrelated event happens to re-attempt.
    /// ACCEPTED LIMITATION (review finding E): the retry resolves the *active* binding, so a connect
    /// gated during UNBOUND new-sensor discovery (activePeripheralIdentifier == nil) is not re-fired
    /// here — rediscovery / the next scan covers it once the window drains. Discovery-scoped pairing
    /// latency only, not a bound-steady-state gap; tracked as a soak follow-up.
    private func scheduleGatedConnectRetry(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        guard !bindingState.gatedRetryScheduled else { return }
        bindingState.gatedRetryScheduled = true
        let gen = bindingGeneration
        let pid = peripheral.identifier
        let oldest = bindingState.recentConnectIssueTimes.min() ?? Date()
        let drainIn = max(1, Self.connectGateWindow - Date().timeIntervalSince(oldest) + 1)
        managerQueue.asyncAfter(deadline: .now() + drainIn) { [weak self] in
            guard let self else { return }
            // review B: a stale closure from a prior binding must NOT clear the new binding's flag.
            guard self.bindingGeneration == gen else { return }
            self.bindingState.gatedRetryScheduled = false
            // review F: resolve the current peripheral by identifier (the object can be replaced by a
            // later retrieve/restore for the same UUID); only retry the still-active, disconnected binding.
            guard self.activePeripheralIdentifier == pid, let peripheral = self.activePeripheral,
                  peripheral.identifier == pid,
                  peripheral.state != .connected, peripheral.state != .connecting else { return }
            emitG7Telemetry("connect_gate_retry", "peripheral=\(pid.uuidString)")
            self.connectIfNotInFlight(peripheral)
        }
    }

    /// C-212-1: connect watchdog. `connect()` has no timeout, so a peripheral wedged in `.connecting`
    /// (no didConnect/didFailToConnect) would otherwise be skipped as in_flight by every later
    /// connectIfNotInFlight forever — the build-211 multi-hour in-flight stall. While the active
    /// binding has a pending connect (connectIssuedAt set), re-check every `connectAttemptTimeout`
    /// (330 s, TRIO-101):
    ///   - `.connecting` past the timeout → wedged: cancel and keep watching. Cancelling a pending
    ///     connect may fire NO delegate callback and CB clears state asynchronously, so we must not
    ///     rescan now (an immediate connectIfNotInFlight would skip as in_flight and re-wedge) — keep
    ///     watching until state actually leaves `.connecting`.
    ///   - `.disconnecting` → a cancel is settling: keep watching, don't re-issue yet.
    ///   - `.disconnected` with the attempt still pending → the cancel settled without a callback
    ///     clearing the marker: re-issue via the standard retrieve+connect path, which re-arms a fresh
    ///     watchdog (so this chain ends here; no double-arm).
    /// The watchdog clears connectIssuedAt on a `.connected` tick; an explicit `disconnect()` and
    /// binding resets also clear it. Callbacks (didConnect/didDisconnect/didFailToConnect) do NOT, so a
    /// belated callback from a cancelled attempt can't disarm a newer attempt's watchdog.
    /// C-217 Task 2: on the second+ `.connecting` tick (`connectWedgeTicks >= 2`) with escalation
    /// enabled, emit `connect_wedge_persistent` and escalate to central re-init instead of repeating
    /// the cancel-and-reschedule loop (cancel-with-no-callback wedges survive identical retries).
    /// Generation-guarded and pinned to the exact attempt; re-issue is C-210-7-gated.
    /// TRIO-101: the timeout is 330 s (one 300 s sensor period + margin). Each tick records its
    /// intended deadline; if a `.connecting` tick runs more than `connectWatchdogLateTickThreshold`
    /// late, the process was suspended and likely just woken by this connection completing, so it is
    /// NOT cancelled: emit `connect_timeout_deferred` and re-check once `connectWatchdogRecheckDelay`
    /// later (same guards, no further deferral, no wedge tick counted). The deferral replaces the
    /// tick — still exactly one pending closure.
    private func scheduleConnectTimeout(_ peripheral: CBPeripheral, deferredRecheck: Bool = false) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let gen = bindingGeneration
        let pid = peripheral.identifier
        let issuedAt = bindingState.connectIssuedAt
        let delay = deferredRecheck ? Self.connectWatchdogRecheckDelay : Self.connectAttemptTimeout
        let intendedAt = Date().addingTimeInterval(delay)
        managerQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard self.bindingGeneration == gen,
                  self.activePeripheralIdentifier == pid,
                  self.bindingState.connectIssuedAt == issuedAt,
                  let peripheral = self.activePeripheral, peripheral.identifier == pid else { return }
            let lateness = Date().timeIntervalSince(intendedAt)
            let action = Self.connectWatchdogAction(
                state: peripheral.state,
                lateness: lateness,
                alreadyDeferred: deferredRecheck,
                wedgeTicksAfterThisTick: self.bindingState.connectWedgeTicks + 1,
                escalationEnabled: G7BackgroundHints.isConnectWedgeEscalationEnabled
            )
            switch action {
            case .deferRecheck:
                emitG7Telemetry(
                    "connect_timeout_deferred",
                    "peripheral=\(pid.uuidString) lateness_s=\(Int(lateness)) scope=bound"
                )
                self.scheduleConnectTimeout(peripheral, deferredRecheck: true)
            case .escalate, .cancelAndRewatch:
                self.bindingState.connectWedgeTicks += 1
                let ticks = self.bindingState.connectWedgeTicks
                let ageS = Int(Date().timeIntervalSince(issuedAt ?? Date()))
                if action == .escalate {
                    // Debounce emit to once-per-wedge; escalation is still attempted every tick.
                    if !self.bindingState.wedgePersistentEmitted {
                        emitG7Telemetry(
                            "connect_wedge_persistent",
                            "peripheral=\(pid.uuidString) age_s=\(ageS) ticks=\(ticks) \(self.rssiTelemetrySuffix())"
                        )
                        self.bindingState.wedgePersistentEmitted = true
                    }
                    if self.escalateWedgedConnect(peripheral) {
                        return
                    }
                    // reinit suppressed (Task-4 off or 120s guard) -> keep C-212-1 recovery alive
                }
                emitG7Telemetry(
                    "connect_timeout",
                    "peripheral=\(pid.uuidString) age_s=\(ageS) lateness_s=\(Int(lateness)) \(self.rssiTelemetrySuffix())"
                )
                self.centralManager.cancelPeripheralConnection(peripheral)
                self.scheduleConnectTimeout(peripheral)
            case .rewatch:
                self.scheduleConnectTimeout(peripheral)
            case .reissue:
                emitG7Telemetry("connect_timeout_reissue", "peripheral=\(pid.uuidString)")
                self.managerQueue_scanForPeripheral()
                // review #2: if the reissue didn't start a new connect (gated / retrieve-miss /
                // delegate .ignore), connectIssuedAt is unchanged and no fresh watchdog was armed —
                // keep watching so a gated tick can't strand recovery.
                if self.bindingState.connectIssuedAt == issuedAt {
                    self.scheduleConnectTimeout(peripheral)
                }
            case .settled:
                // review #4: normally didConnect already cleared the marker (we never reach here);
                // clear defensively in case that callback was missed, then stop.
                if peripheral.state == .connected {
                    self.bindingState.connectIssuedAt = nil
                }
            }
        }
    }

    /// C-217 Task 2+4: a `.connecting` peripheral whose `cancelPeripheralConnection` yields no
    /// delegate callback cannot be cleared at the peripheral level — retrieve/rescan return the same
    /// cached in-flight object and `connectIfNotInFlight` skips it as in_flight. Escalate to central
    /// re-init, which drops the wedged peripheral reference entirely.
    private func escalateWedgedConnect(_ peripheral: CBPeripheral) -> Bool {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        return reinitCentral(reason: "wedge_escalation")
    }

    /// C-217 Task 4: replace the `CBCentralManager` to clear a peripheral wedged in `.connecting`
    /// that survives repeated cancel-with-no-callback cycles. Does NOT rescan or re-register here —
    /// the fresh central's `centralManagerDidUpdateState(.poweredOn)` handles both.
    ///
    /// ⚠️ REVIEW RISK: holding a NEW `CBCentralManager` with the SAME restore identifier
    /// (`com.loudnate.CGMBLEKit`) while the outgoing one deallocates. Verify: old central's
    /// `delegate=nil` + dropped reference → clean dealloc; no duplicate-restore-id warning; no
    /// double-delivery of callbacks during the swap window.
    ///
    /// Fallback if central-swap proves unsafe: do NOT recreate the central; instead
    /// `activePeripheralManager = nil` + full binding reset + `managerQueue_scanForPeripheral()`
    /// (weaker — may not clear a truly stuck `.connecting`, but no central-swap risk).
    @discardableResult
    private func reinitCentral(reason: String) -> Bool {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        guard G7BackgroundHints.isCentralReinitEnabled else { return false }
        // Never take a live link down on our own initiative (phone and watch may each hold one to the sensor).
        if let active = activePeripheral, active.state == .connected {
            emitG7Telemetry("central_reinit_refused", "reason=\(reason) active_state=connected")
            return false
        }
        if let last = lastCentralReinitAt, Date().timeIntervalSince(last) < Self.centralReinitMinInterval {
            return false
        }
        let activeState = activePeripheral?.state.rawValue
        emitG7Telemetry(
            "central_reinit",
            "reason=\(reason) active_state=\(activeState.map(String.init) ?? "nil") \(rssiTelemetrySuffix())"
        )
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        managerQueue_stopScanning()
        centralManager.delegate = nil
        // Drop the wedged peripheral reference, but keep the binding's identifier: the fresh central
        // retrieves the sensor by it on the next poweredOn scan path. The adoption callback is
        // suppressed because upstream's delegate persists a nil adoption as "sensor let go of"
        // (it would clear the stored peripheral identifier of a configured-by-another-controller sensor).
        let boundIdentifier = activePeripheralIdentifier
        bindingState = BindingBLEState()
        // Old central's daemon requests die with it; clear lodged state so relodge() on the new central isn't a no-op.
        acquisitionArm?.radioDown()
        bindingGeneration += 1
        pendingDiscoveryConnects.removeAll()
        managedPeripherals.removeAll()
        suppressAdoptNotification = true
        activePeripheralManager = nil
        suppressAdoptNotification = false
        lockedPeripheralIdentifier.value = boundIdentifier
        receivedGlucoseSinceConnect = false
        lastCentralReinitAt = Date()
        centralManager = makeCentralManager(queue: managerQueue)
        return true
    }

    /// C-216-W7: discovery-scoped sibling of `scheduleConnectTimeout`, for connects issued (or
    /// adopted) while the peripheral is NOT the active binding. Same recurring shape as C-212-1:
    ///   - `.connecting` past the timeout → cancel and keep watching (a cancelled pending connect may
    ///     fire no callback and CB clears state asynchronously).
    ///   - `.disconnecting` → a cancel is settling: keep watching.
    ///   - `.disconnected` → clear the marker and re-enter `managerQueue_scanForPeripheral()`;
    ///     re-issuing `scanForPeripherals` restarts the scan session, which resets the scanner's
    ///     duplicate filter (allowDuplicates=false otherwise suppresses a repeat didDiscover for this
    ///     peripheral), so the sensor can be rediscovered and re-connected via the normal gated path.
    ///   - `.connected` → clear and stop (the readied/auth path owns it now).
    /// If the peripheral has become the ACTIVE binding meanwhile, ownership passes to the C-212-1
    /// watchdog and this chain retires. Markers are cleared ONLY here (no delegate callback clears
    /// them) — the `connectIssuedAt` invariant — so a belated callback from a cancelled attempt
    /// cannot disarm a newer attempt's chain. No bindingGeneration guard on purpose: discovery
    /// attempts are binding-independent and stale-attempt cleanup must survive binding resets.
    /// All reissue paths remain C-210-7-gated via connectIfNotInFlight.
    private func scheduleDiscoveryConnectTimeout(_ peripheral: CBPeripheral, deferredRecheck: Bool = false) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let pid = peripheral.identifier
        let issuedAt = pendingDiscoveryConnects[pid]
        // TRIO-101: same 330 s timeout and late-tick deferral as the bound watchdog (scope=discovery).
        let delay = deferredRecheck ? Self.connectWatchdogRecheckDelay : Self.connectAttemptTimeout
        let intendedAt = Date().addingTimeInterval(delay)
        managerQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // Superseded (a newer issue/adopt re-stamped the marker) or already retired.
            guard let issuedAt, self.pendingDiscoveryConnects[pid] == issuedAt else { return }
            // Became the active binding since — the C-212-1 watchdog owns it now.
            guard pid != self.activePeripheralIdentifier else {
                self.pendingDiscoveryConnects.removeValue(forKey: pid)
                return
            }
            guard let peripheral = self.managedPeripherals[pid]?.peripheral
                ?? self.centralManager.retrievePeripherals(withIdentifiers: [pid]).first else {
                self.pendingDiscoveryConnects.removeValue(forKey: pid)
                return
            }
            let lateness = Date().timeIntervalSince(intendedAt)
            let action = Self.connectWatchdogAction(
                state: peripheral.state,
                lateness: lateness,
                alreadyDeferred: deferredRecheck,
                wedgeTicksAfterThisTick: 0,
                escalationEnabled: false
            )
            switch action {
            case .deferRecheck:
                emitG7Telemetry(
                    "connect_timeout_deferred",
                    "peripheral=\(pid.uuidString) lateness_s=\(Int(lateness)) scope=discovery"
                )
                self.scheduleDiscoveryConnectTimeout(peripheral, deferredRecheck: true)
            case .cancelAndRewatch, .escalate:
                let ageS = Int(Date().timeIntervalSince(issuedAt))
                emitG7Telemetry("discovery_connect_timeout", "peripheral=\(pid.uuidString) age_s=\(ageS)")
                self.centralManager.cancelPeripheralConnection(peripheral)
                self.scheduleDiscoveryConnectTimeout(peripheral)
            case .rewatch:
                self.scheduleDiscoveryConnectTimeout(peripheral)
            case .reissue:
                self.pendingDiscoveryConnects.removeValue(forKey: pid)
                emitG7Telemetry("discovery_connect_timeout_rescan", "peripheral=\(pid.uuidString)")
                self.managerQueue_scanForPeripheral()
            case .settled:
                if peripheral.state == .connected {
                    self.pendingDiscoveryConnects.removeValue(forKey: pid)
                }
            }
        }
    }

    // MARK: - Accessors

    var isScanning: Bool {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        var isScanning = false
        managerQueue.sync {
            isScanning = centralManager.isScanning
        }
        return isScanning
    }

    var isConnected: Bool {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        var isConnected = false
        managerQueue.sync {
            isConnected = activePeripheral?.state == .connected
        }
        return isConnected
    }

    /// C-216-B / W-7a: public diagnostics snapshot, contracted with a parallel adapter change — see
    /// `G7BLEDiagnosticsSnapshot`'s doc comment for the "unwatched pending connect" fingerprint this
    /// exists to surface. Same `notOnQueue` + `managerQueue.sync` pattern as `isScanning`/`isConnected`.
    func diagnosticsSnapshot() -> G7BLEDiagnosticsSnapshot {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        var snapshot: G7BLEDiagnosticsSnapshot!
        managerQueue.sync {
            let connectPendingAgeS = bindingState.connectIssuedAt.map { Int(Date().timeIntervalSince($0)) }
            let secondsSinceLastDiscover = lastDiscoverAt.map { Int(Date().timeIntervalSince($0)) }
            snapshot = G7BLEDiagnosticsSnapshot(
                centralStateRaw: centralManager.state.rawValue,
                isScanning: centralManager.isScanning,
                activePeripheralStateRaw: activePeripheral?.state.rawValue,
                connectPendingAgeS: connectPendingAgeS,
                secondsSinceLastDiscover: secondsSinceLastDiscover,
                lastDiscoverRSSI: lastDiscoverRSSI
            )
        }
        return snapshot
    }

    /// The manager already attached to this peripheral, if there is one. A
    /// candidate dropped from `managedPeripherals` on disconnect is still the
    /// peripheral's delegate, and may still have a handshake running; a
    /// second manager would take the delegate role from it, and its commands
    /// would never hear back.
    private func makeOrReusePeripheralManager(_ peripheral: CBPeripheral) -> G7PeripheralManager {
        if let existing = peripheral.delegate as? G7PeripheralManager {
            return existing
        }
        return G7PeripheralManager(peripheral: peripheral, configuration: .dexcomG7, centralManager: centralManager)
    }

    func handleDiscoveredPeripheral(_ peripheral: CBPeripheral, advertisementData: [String: Any] = [:], rssi: NSNumber = 127, peerConnected: Bool = false) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        if let delegate = delegate {
            switch delegate.bluetoothManager(self, shouldConnectPeripheral: peripheral, advertisementData: advertisementData, rssi: rssi) {
            case .makeActive:
                log.default("Making peripheral active: %{public}@", peripheral.identifier.uuidString)

                // C-210-6 (review round 3, M-a / High#2): a re-bind to a DIFFERENT peripheral changes
                // the binding WITHOUT going through forgetPeripheral. Reset binding-scoped recovery
                // state + bump the generation so prior-binding stall/throttle/retry state can't leak in
                // and a pending gated-retry closure no-ops. Steady-state reconnects (same id) skip this.
                if activePeripheralIdentifier != peripheral.identifier {
                    bindingState = BindingBLEState()
                    bindingGeneration += 1
                }

                if let peripheralManager = activePeripheralManager {
                    if peripheralManager.peripheral.identifier != peripheral.identifier {
                        delegate.bluetoothManager(self, didAdoptPeripheral: peripheral.identifier)
                    }
                    peripheralManager.peripheral = peripheral
                    // Swapping `.peripheral` on the existing manager does NOT fire the
                    // activePeripheralManager didSet that maintains activePeripheralIdentifier, so set it
                    // explicitly — otherwise the retry guards compare against a stale UUID (M-a).
                    lockedPeripheralIdentifier.value = peripheral.identifier
                } else {
                    activePeripheralManager = makeOrReusePeripheralManager(peripheral)
                    activePeripheralManager?.delegate = self
                }
                self.managedPeripherals[peripheral.identifier] = activePeripheralManager
                if let arm = acquisitionArm {
                    arm.found(peripheral)
                } else {
                    self.connectIfNotInFlight(peripheral)
                }

            case .identify:
                if !peerConnected, peripheral.state == .disconnected,
                   let last = lastIdentifyConnect[peripheral.identifier],
                   Date().timeIntervalSince(last) < Self.identifyConnectInterval {
                    log.default("Not connecting to %{public}@: identify link less than %d s ago", peripheral.identifier.uuidString, Int(Self.identifyConnectInterval))
                    return
                }
                if peripheral.state == .disconnected {
                    lastIdentifyConnect[peripheral.identifier] = Date()
                }
                fallthrough

            case .connect:
                // Pairing hears repeat advertisements from the same candidate;
                // building a second manager for one peripheral leaves the first
                // as an orphaned delegate and loses handshake traffic.
                if let existingManager = self.managedPeripherals[peripheral.identifier] {
                    existingManager.peripheral = peripheral
                    if peripheral.state != .connected, peripheral.state != .connecting {
                        log.default("Reconnecting to peripheral: %{public}@", peripheral.identifier.uuidString)
                        self.connectIfNotInFlight(peripheral)
                    }
                } else {
                    log.default("Connecting to peripheral: %{public}@", peripheral.identifier.uuidString)
                    let peripheralManager = makeOrReusePeripheralManager(peripheral)
                    peripheralManager.delegate = self
                    self.managedPeripherals[peripheral.identifier] = peripheralManager
                    self.connectIfNotInFlight(peripheral)
                }
            case .ignore:
                break
            }
        }
    }

    override var debugDescription: String {
        return [
            "## BluetoothManager",
            activePeripheralManager.map(String.init(reflecting:)) ?? "No peripheral",
        ].joined(separator: "\n")
    }
}


extension G7BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        activePeripheralManager?.centralManagerDidUpdateState(central)
        log.default("%{public}@: %{public}@", #function, String(describing: central.state.rawValue))

        switch central.state {
        case .poweredOn:
            // C-217 Task 4: observe restore-identifier reuse — a small since_reinit_s here traces
            // reinit → central_powered_on → scan after a central swap.
            emitG7Telemetry(
                "central_powered_on",
                "since_reinit_s=\(lastCentralReinitAt.map { Int(Date().timeIntervalSince($0)) } ?? -1)"
            )
            // C-208-16a: register for connection events at every poweredOn, not only inside the
            // scan branch of `managerQueue_scanForPeripheral`. The bound steady-state attaches
            // via stored_id (pending connect, no scan — 95–97% of attaches in telemetry), so
            // scan-branch-only registration left connection events unregistered for most of the
            // process lifetime. Registration dies with the process (build-190 lesson) — this is
            // the per-process re-arm site. Re-registering later in the scan branch is harmless
            // (the OS replaces the prior registration).
            central.registerForConnectionEvents(options: [CBConnectionEventMatchingOption.serviceUUIDs: [
                SensorServiceUUID.advertisement.cbUUID,
                SensorServiceUUID.cgmService.cbUUID
            ]])
            managerQueue_handleRestoredPeripherals()
            managerQueue_scanForPeripheral()
        case .unknown, .unsupported:
            // Possibly CoreBluetooth's false report (see `schedulePoweredOnRecheck`): on a watch, a second
            // central claiming the restore identifier gets `.unsupported` and no corrective update. Waiting
            // for a scan request would wait for ever: nothing asks once this arrives.
            reconnectLog("Bluetooth reported \(central.state == .unknown ? "unknown" : "unsupported") to the sensor connection; rechecking")
            schedulePoweredOnRecheck()
            fallthrough
        case .resetting, .poweredOff, .unauthorized:
            fallthrough
        @unknown default:
            acquisitionArm?.radioDown()
            if central.isScanning {
                log.default("Stopping scan on central not powered on")
                central.stopScan()
            }
        }
        delegate?.bluetoothManagerScanningStatusDidChange(self)
    }

    // A daemon-held connect relaunches the app for the link; this is where the relaunch hands it back.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard delegate?.bluetoothManagerShouldAcceptRestoredPeripherals(self) ?? true else {
            log.default("Ignoring restored peripherals: delegate is not accepting them")
            return
        }

        let restoredFromState = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]
        // M2: make CB state restoration observable in telemetry. `willRestoreState` previously logged
        // only via OSLog (invisible to BetterStack), so whether watchOS ever relaunches us for BLE was
        // unmeasurable. C-217 Task 4: since_reinit_s + restored_ids observe restore-identifier reuse — a
        // small since_reinit_s is the undocumented in-process replay; restored_ids shows wedged re-inheritance.
        let restoredIdsStr: String
        if let peripherals = restoredFromState, !peripherals.isEmpty {
            restoredIdsStr = peripherals.map { $0.identifier.uuidString }.joined(separator: ",")
        } else {
            restoredIdsStr = "none"
        }
        emitG7Telemetry(
            "will_restore_state",
            "restored_peripherals=\(restoredFromState?.count ?? 0) since_reinit_s=\(lastCentralReinitAt.map { Int(Date().timeIntervalSince($0)) } ?? -1) restored_ids=\(restoredIdsStr)"
        )

        if let peripherals = restoredFromState {
            let line = "RESTORED by the system — relaunched for Bluetooth with \(peripherals.count) peripheral(s): "
                + peripherals.map { "\($0.name ?? "unnamed") state=\($0.state.rawValue)" }.joined(separator: ", ")
            log.default("%{public}@", line)
            delegate?.bluetoothManager(self, logEvent: line)
            if acquisitionArm != nil {
                for peripheral in peripherals {
                    log.default("Restoring peripheral from state: %{public}@", peripheral.identifier.uuidString)
                    handleDiscoveredPeripheral(peripheral)
                    acquisitionArm?.restored(peripheral)
                    if central.state != .poweredOn, peripheral.state == .connected {
                        armDeferredRestoredPeripherals.append(peripheral)
                    }
                }
            } else {
                restoredPeripherals = peripherals
                if central.state == .poweredOn {
                    managerQueue_handleRestoredPeripherals()
                }
            }
        }
    }

    // CoreBluetooth drops a connect made before power-on, leaving a restored peripheral
    // connecting with no request behind it; a restored connected one gets no didConnect.
    private func managerQueue_handleRestoredPeripherals() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        // TRIO-148: re-deliver links the arm deferred before poweredOn; `restored()` now synthesizes
        // didConnect itself. Never cancels or re-kicks a link: only still-connected, wanted ones.
        let armDeferred = armDeferredRestoredPeripherals
        armDeferredRestoredPeripherals = []
        if acquisitionArm != nil {
            for peripheral in armDeferred where peripheral.state == .connected
                && (peripheral.identifier == activePeripheralIdentifier || managedPeripherals[peripheral.identifier] != nil) {
                emitG7Telemetry("restored_connected_resumed", "timing=powered_on path=arm peripheral=\(peripheral.identifier.uuidString)")
                acquisitionArm?.restored(peripheral)
            }
        }

        let peripherals = restoredPeripherals
        restoredPeripherals = []
        for peripheral in peripherals {
            log.default("Restoring peripheral from state: %{public}@", peripheral.identifier.uuidString)
            let wasManaged = managedPeripherals[peripheral.identifier] != nil
            handleDiscoveredPeripheral(peripheral)
            if !wasManaged, peripheral.state == .connected, peripheral != activePeripheral,
               managedPeripherals[peripheral.identifier] != nil {
                centralManager(centralManager, didConnect: peripheral)
            }
        }

        // TRIO-101: restore does not re-deliver didConnect for a link already up, and with the arm off
        // nothing else starts auth/session. This runs only once the central is poweredOn.
        #if os(watchOS)
        let isWatchOS = true
        #else
        let isWatchOS = false
        #endif
        if let active = peripherals.first(where: { $0.identifier == activePeripheralIdentifier }),
           Self.restoredConnectedResume(
               isWatchOS: isWatchOS,
               armActive: acquisitionArm != nil,
               isActivePeripheral: true,
               state: active.state,
               centralPoweredOn: centralManager.state == .poweredOn
           ) == .resumeNow {
            emitG7Telemetry("restored_connected_resumed", "timing=powered_on peripheral=\(active.identifier.uuidString)")
            centralManager(centralManager, didConnect: active)
        }

        // TRIO-101: cancel restored connects to peripherals the delegate declined (old, expired sensors).
        // Stock path only; `cancelStaleRestoredConnects` re-checks the predicate and the arm itself.
        cancelStaleRestoredConnects(peripherals, timing: "powered_on")
    }

    /// TRIO-101: cancels restored connects to peripherals the delegate declined. Re-evaluates the
    /// predicate at run time (state may have changed since restore). Stock path only.
    private func cancelStaleRestoredConnects(_ peripherals: [CBPeripheral], timing: String) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard acquisitionArm == nil else { return }

        var cancelled = 0
        for peripheral in peripherals {
            let id = peripheral.identifier
            if Self.shouldCancelStaleRestoredConnect(
                hasActiveBinding: activePeripheralIdentifier != nil,
                isActivePeripheral: id == activePeripheralIdentifier,
                state: peripheral.state,
                isManaged: managedPeripherals[id] != nil,
                isPendingDiscovery: pendingDiscoveryConnects[id] != nil
            ) {
                centralManager.cancelPeripheralConnection(peripheral)
                cancelled += 1
                emitG7Telemetry("restored_stale_connect_cancelled", "peripheral=\(id.uuidString) name=\(peripheral.name ?? "unnamed") timing=\(timing)")
            }
        }
        if cancelled > 0 {
            emitG7Telemetry("restored_stale_connects", "cancelled=\(cancelled) restored=\(peripherals.count) timing=\(timing)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.default("%{public}@: %{public}@, data = %{public}@", #function, peripheral, String(describing: advertisementData))

        // C-216-A: last-discover RSSI baseline, stamped onto later attach_path/connect_timeout
        // telemetry. Bounded rate — the scan is `allowDuplicates=false`, so this is at most once
        // per peripheral per discovery cycle, not per-advertisement.
        lastDiscoverAt = Date()
        lastDiscoverRSSI = RSSI.intValue
        emitG7Telemetry("did_discover", "peripheral=\(peripheral.identifier.uuidString) rssi=\(RSSI.intValue) bound=\(activePeripheralIdentifier != nil)")

        managerQueue.async {
            self.handleDiscoveredPeripheral(peripheral, advertisementData: advertisementData, rssi: RSSI)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        emitG7Telemetry("did_connect", "peripheral=\(peripheral.identifier.uuidString)")
        // Start discovery before anything else; a shared link can end within a couple of seconds.
        if acquisitionArm == nil, peripheral == activePeripheral, let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.startEarlySetup(subscribing: delegate?.bluetoothManagerEarlySubscriptions(self) ?? [])
        }

        acquisitionArm?.connected(peripheral)

        log.default("%{public}@: %{public}@", #function, peripheral)

        if peripheral == activePeripheral {
            if acquisitionArm == nil {
                holdLink(reason: "G7 link", upTo: 30)
            }
        }

        if let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.centralManager(central, didConnect: peripheral)
            // C-216-A: opportunistic RSSI sample on connect; result arrives async via
            // `peripheralManager(_:didReadRSSI:error:)`. Read-only — CoreBluetooth serializes this
            // against the connection's other GATT operations on its own delegate queue.
            peripheral.readRSSI()

            if let delegate = delegate, case .poweredOn = centralManager.state, case .connected = peripheral.state {
                if delegate.bluetoothManager(self, readied: peripheralManager) {
                    managerQueue_stopScanning()
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        // C-212-1 (review #1): do NOT clear connectIssuedAt here. A belated callback from a CANCELLED
        // connect can arrive after the watchdog already re-issued a new connect; clearing the marker
        // then would kill the NEW attempt's watchdog and re-wedge. connectIssuedAt is owned by connect
        // issue (set) and the watchdog (which clears it on a `.connected` tick); the reconnect below
        // reissues and overwrites it.
        log.default("%{public}@: %{public}@", #function, peripheral)
        // Ignore errors indicating the peripheral disconnected remotely, as that's expected behavior
        if let error = error as NSError?, CBError(_nsError: error).code != .peripheralDisconnected {
            log.error("%{public}@: %{public}@", #function, error)
            // TRIO-101 review: only the ACTIVE peripheral's failure is a readying failure of the active
            // sensor; declined/stray peripherals (e.g. the stale-restored-connect cancel) must not be.
            if peripheral.identifier == activePeripheralIdentifier, let peripheralManager = activePeripheralManager {
                self.delegate?.bluetoothManager(self, readyingFailed: peripheralManager, with: error)
            }
        }

        if let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.endEarlySetup()
            let remoteDisconnect: Bool
            if let error = error as NSError?, CBError(_nsError: error).code == .peripheralDisconnected {
                remoteDisconnect = true
            } else {
                remoteDisconnect = false
            }
            self.delegate?.peripheralDidDisconnect(self, peripheralManager: peripheralManager, wasRemoteDisconnect: remoteDisconnect)
        }

        if peripheral != activePeripheral {
            managedPeripherals.removeValue(forKey: peripheral.identifier)
        }

        if acquisitionArm?.disconnected(peripheral, error: error) == true { return }
        resumeAfterLinkEnded(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        // C-212-1 (review #1): do NOT clear connectIssuedAt here (see didDisconnect) — a belated
        // callback from a cancelled attempt must not kill a newer attempt's watchdog.
        emitG7Telemetry(
            "did_fail_to_connect",
            "peripheral=\(peripheral.identifier.uuidString) error=\(error?.localizedDescription ?? "nil")"
        )

        log.error("%{public}@: %{public}@", #function, String(describing: error))
        // TRIO-101 review: forward only for the ACTIVE peripheral (see didDisconnect).
        if let error = error, peripheral.identifier == activePeripheralIdentifier, let peripheralManager = activePeripheralManager {
            self.delegate?.bluetoothManager(self, readyingFailed: peripheralManager, with: error)
        }

        if acquisitionArm?.failedToConnect(peripheral, error: error) == true { return }

        if peripheral != activePeripheral {
            managedPeripherals.removeValue(forKey: peripheral.identifier)
        }

        resumeAfterLinkEnded(peripheral)
    }
}


extension G7BluetoothManager: G7PeripheralManagerDelegate {
    func peripheralManager(_ manager: G7PeripheralManager, didReadRSSI RSSI: NSNumber, error: Error?) {
        // C-216-A: result of the opportunistic `readRSSI()` issued in `didConnect`. Telemetry plus
        // the upstream forward — the discover-time sample in `lastDiscoverRSSI` is what
        // `attach_path`/`connect_timeout` stamp.
        emitG7Telemetry("rssi_read", "value=\(RSSI.intValue) error=\(error?.localizedDescription ?? "nil")")
        delegate?.bluetoothManager(self, peripheralManager: manager, didReadRSSI: RSSI, error: error)
    }

    func peripheralManagerDidUpdateName(_ manager: G7PeripheralManager) {
    }

    func peripheralManagerDidConnect(_ manager: G7PeripheralManager) {
    }

    func completeConfiguration(for manager: G7PeripheralManager) throws {
    }

    func peripheralManager(_ manager: G7PeripheralManager, didUpdateValueFor characteristic: CBCharacteristic) {
        guard let value = characteristic.value else {
            return
        }

        switch CGMServiceCharacteristicUUID(rawValue: characteristic.uuid.uuidString.uppercased()) {
        case .none, .communication?, .certificate?:
            // The certificate characteristic only carries handshake payloads,
            // which the authenticator collects through an installed handler.
            return
        case .control?:
            self.delegate?.bluetoothManager(self, peripheralManager: manager, didReceiveControlResponse: value)
        case .backfill?:
            self.delegate?.bluetoothManager(self, didReceiveBackfillResponse: value)
        case .authentication?:
            self.delegate?.bluetoothManager(self, peripheralManager: manager, didReceiveAuthenticationResponse: value)
        }
    }
}
