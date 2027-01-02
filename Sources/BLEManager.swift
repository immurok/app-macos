import AuthInjectionKit
/*
 * BLEManager.swift - BLE communication with immurok device
 *
 * Connects to CH592F via custom GATT service for authentication
 */

import AppKit
import CoreBluetooth
import Foundation
import FirmwareUpdateKit

// MARK: - BLE UUIDs

// 128-bit random v4 UUIDs — original 12340010-...-00805f9b34fb pattern
// piggybacked on the SIG Bluetooth Base UUID, which is reserved for
// SIG-assigned values; non-conformant for a vendor service. Replaced as
// part of the pre-mass-production cleanup before SIG QDID issuance.
let IMMUROK_SERVICE_UUID = CBUUID(string: "45529919-7668-48f9-b9fe-e4eabe6595d9")
let IMMUROK_CMD_CHAR_UUID = CBUUID(string: "8a537e1f-3992-4b2c-8b77-8d4e778186e1")
let IMMUROK_RSP_CHAR_UUID = CBUUID(string: "76a1660d-8cf6-44d1-b3fc-70486028e289")

// Device Information Service (standard BLE 0x180A)
let DEVICE_INFO_SERVICE_UUID = CBUUID(string: "180A")
let FIRMWARE_REV_CHAR_UUID = CBUUID(string: "2A26")

// Battery Service (standard BLE 0x180F) — subscribed for push-driven
// battery level updates. Firmware already runs Batt_MeasLevel every 5 min
// regardless of subscribers (macOS HID UI subscribes by default), so this
// adds zero device-side power cost; we just receive the same notify the
// system menu bar receives.
let BATTERY_SERVICE_UUID = CBUUID(string: "180F")
let BATTERY_LEVEL_CHAR_UUID = CBUUID(string: "2A19")

// OTA Service — moved off 0xFEE0/FEE1 (SIG Member Service UUID range
// already allocated to other companies — Anhui Huami / Xiaomi cluster)
// to 128-bit random v4 UUIDs to avoid both the cross-vendor scan
// collision and the technical allocation issue.
let OTA_SERVICE_UUID = CBUUID(string: "d29005de-1391-4a54-8168-bf4e3c080430")
let OTA_CHAR_UUID = CBUUID(string: "c75f4c30-9a2d-4445-92e0-0e034c53d092")

// MARK: - Commands

enum ImmurokCommand: UInt8 {
    case getStatus = 0x01
    case getBattRaw = 0x02
    // 实际连接参数（链路层当前生效值，非 PPCP 愿望值），固件 1.7.2+
    // -> [0x03][OK][interval:2 BE][latency:2 BE][timeout:2 BE]
    case getConnParams = 0x03
    case enrollStart = 0x10
    case enrollCancel = 0x11
    case deleteFP = 0x12
    case fpList = 0x13
    // 指纹诊断模式（固件 1.9.5+）。载荷 [on]，开着时设备用 0x24 通知上报每次
    // 触摸的结局，且不发 0x21（不解锁）。60 秒自动失效，需要续期。
    case fpDiag = 0x14
    case fpMatchAck = 0x22
    case pairInit = 0x30
    case pairConfirm = 0x31
    case pairStatus = 0x32
    case authRequest = 0x33
    // Notification cmd from device:
    //   [0x34, 0x00=timeout, 0x01=按键已按下, 0x02=长按取消, 0x03=指纹已通过]
    case pairButton = 0x34
    case authRevoke = 0x35
    case gateCancel = 0x37
    case challenge = 0x38
    // 双主机槽位（spec 2026-08-03-dual-host-design.md）
    case slotStatus = 0x39
    case slotClear = 0x3C
    case keyCount = 0x60
    case keyRead = 0x61
    case keyWrite = 0x62
    case keyDelete = 0x63
    case keyCommit = 0x64
    case keySign = 0x65
    case keyGetPub = 0x66
    case keyGenerate = 0x67
    case keyResult = 0x68
    case keyOTPGet = 0x69
}

/// 诊断模式下设备上报的一次触摸结局：[0x24][code][ack][slot][score:2 LE][ms:2 LE]
struct FingerprintDiagEvent {
    enum Outcome: UInt8 {
        case match = 0        // Device accepted the match
        case legacyRejection = 1  // Older firmware declined the sensor match
        case noMatch = 2      // 模组搜索未命中
        case noImage = 3      // 超时没搜成；ack 是最后一次提特征失败的确认码
        case noFinger = 4     // 上电后没看到手指（一碰即走）
        case learn = 5        // 命中之后的自学习（固件 1.9.6+）：ack 0 = 模组做了比对，分数是它这次给的
    }
    let outcome: Outcome
    let ack: UInt8
    let slot: Int
    let score: Int
    let elapsedMs: Int

    init?(_ data: Data) {
        guard data.count == 8, data[data.startIndex] == 0x24,
              let outcome = Outcome(rawValue: data[data.startIndex + 1]) else { return nil }
        let b = [UInt8](data)
        self.outcome = outcome
        ack = b[2]
        slot = Int(b[3])
        score = Int(b[4]) | (Int(b[5]) << 8)
        elapsedMs = Int(b[6]) | (Int(b[7]) << 8)
    }
}

// Key categories matching firmware KEYSTORE_CAT_*
enum KeystoreCategory: UInt8 {
    case ssh = 0
    case otp = 1
    case api = 2

    var entrySize: Int {
        switch self {
        case .ssh: return 112
        case .otp: return 92
        case .api: return 160
        }
    }

    var maxEntries: Int {
        switch self {
        case .ssh: return 32
        case .otp: return 128
        case .api: return 50
        }
    }
}

// MARK: - Status

enum ImmurokStatus: UInt8 {
    case ok = 0x00
    case errTimeout = 0x06
    case errFpNotMatch = 0x07
    case waitFingerprint = 0x11
    case errWaitButton = 0xF0     // PAIR_INIT: waiting for physical button confirm
    case errNeedsReset = 0xF1     // PAIR_INIT: device still has fingerprints
    case errBusy = 0xFD
    case errInvalidParam = 0xFE
    case errUnknown = 0xFF
}

enum PairFailureReason: Error {
    case generic
    case needsReset       // Device still has fingerprints; user must factory reset first
    case buttonTimeout    // 30s elapsed without button press
    case buttonCancelled  // User long-pressed to cancel
    case linkParams       // Device refused ECDH: BLE connection params inadequate (0xE1)
    // 双主机槽 2 登记专有
}

// Enrollment status notifications (from device)
// Must match firmware fingerprint.h fp_enroll_event_t
// Single-slot enrollment: 5 spread captures (mode 1) + 1 "back to center" → merge → store
// `.failed` 帧的 current 字段是失败原因（EnrollFailReason），不是采集计数。
enum EnrollEvent: UInt8 {
    case waiting = 0x00
    case captured = 0x01
    case processing = 0x02
    case liftFinger = 0x03
    case complete = 0x04
    case overlap = 0x06   // (mode 1) too much overlap — shift finger, re-press
    case imageSmall = 0x07  // 接触面积太小（压得太靠外），这一次不算，重按（固件 1.9.6+）
    case imageMessy = 0x08  // 图像太乱，这一次不算，重按（固件 1.9.6+）
    case failed = 0xFF
}

/// `BLEManager.enrollStatusNotification` 的 userInfo 编解码。
struct EnrollStatusPayload: Equatable {
    let event: EnrollEvent
    let current: Int
    let total: Int

    init(event: EnrollEvent, current: Int, total: Int) {
        self.event = event; self.current = current; self.total = total
    }

    init?(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[Self.eventKey] as? UInt8, let event = EnrollEvent(rawValue: raw),
              let current = info[Self.currentKey] as? Int,
              let total = info[Self.totalKey] as? Int else { return nil }
        self.init(event: event, current: current, total: total)
    }

    var userInfo: [String: Any] {
        [Self.eventKey: event.rawValue, Self.currentKey: current, Self.totalKey: total]
    }

    private static let eventKey = "event", currentKey = "current", totalKey = "total"
}

// MARK: - Bluetooth Authorization Status

enum BluetoothAuthStatus: Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted
    case unsupported
    case poweredOff
}

// MARK: - Device State

enum BLEDeviceState: Equatable {
    case disconnected
    case connecting
    case connected(name: String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

// MARK: - BLE Manager

class BLEManager: NSObject {

    static let shared = BLEManager()

    // MARK: - State

    private(set) var deviceState: BLEDeviceState = .disconnected
    private(set) var bluetoothAuthStatus: BluetoothAuthStatus = .notDetermined
    private(set) var firmwareVersion: String?
    private(set) var isDeviceVerified: Bool = false

    // MARK: - Callbacks

    var onDeviceConnected: ((String) -> Void)?
    var onDeviceNameChanged: ((String) -> Void)?
    var onDeviceDisconnected: (() -> Void)?
    var onFingerprintMatch: ((UInt16) -> Void)?
    /// Long-press lock-screen request from device (held >= 2s on touch sensor).
    /// Fires regardless of FP match outcome — AppDelegate gates on screen state.
    var onLockRequest: (() -> Void)?
    /// 指纹调试页开着时为 true。此时 0x24 诊断通知交给 onFingerprintDiag，
    /// 0x23 长按改交给 onDiagLongPress（只显示，不锁屏）。只在 BLE 队列上读写。
    private var fpDiagActive = false
    var onFingerprintDiag: ((FingerprintDiagEvent) -> Void)?
    var onDiagLongPress: (() -> Void)?
    /// PAIR_INIT accepted: user must press the device button within 30s to confirm.
    var onPairWaitButton: (() -> Void)?
    /// 登记第二台主机时，设备确认指纹已通过、开始等按键。引导框据此点亮
    /// 第一步的勾 —— 没有这条通知就只能猜，猜出来的勾是假的。
    var onPairFingerprintConfirmed: (() -> Void)?
    /// User pressed the button — ECDH key exchange is now running on the device.
    var onPairButtonConfirmed: (() -> Void)?
    var onPairingCompleted: ((Bool) -> Void)?
    var onEnrollStatus: ((EnrollEvent, Int, Int) -> Void)?
    var onBluetoothStatusChanged: ((BluetoothAuthStatus) -> Void)?
    var onFirmwareVersionRead: ((String) -> Void)?
    /// Fired on every push-notify from the Battery Service (0x180F → 0x2A19).
    /// The firmware sends this only when its computed battLevel actually
    /// changes (every ~5 min on the periodic ADC sample), so this is a low-
    /// frequency, zero-poll source of fresh battery percentage.
    var onBatteryLevelNotified: ((Int) -> Void)?
    /// Called when fingerprint doesn't match during FP gate or AUTH — parameter is remaining attempts
    var onFingerprintAttemptFailed: ((Int) -> Void)?
    var onFingerprintGateApproved: (() -> Void)?
    var onFingerprintGateRequired: (() -> Void)?
    /// Posted when a command enters FP gate (WAIT_FP). UI should prompt "请验证指纹".
    static let fingerprintGateRequiredNotification = Notification.Name("BLEManagerFingerprintGateRequired")

    /// 录入状态帧（0x11）广播。payload 用 `EnrollStatusPayload` 解。
    ///
    /// 为什么不只用 `onEnrollStatus` 闭包：那是单槽属性，谁后赋值谁赢。向导页、
    /// 设置页「设备」标签、指纹页各持一个 FingerprintViewModel，三者同时存在时
    /// 只有最后创建的那个能收到捕获帧，其余的录入 sheet 永远停在「请放手指」
    ///（2026-10-23 真机踩到：设置窗口开着时向导录入看似没反应，设备其实在录）。
    /// UI 一律监听本通知；闭包保留给 AppDelegate 的 PAM 转发和 TestHooks 链式钩子。
    static let enrollStatusNotification = Notification.Name("BLEManagerEnrollStatus")

    /// 在主线程同时触发闭包与广播。static 便于单测，不需要 BLEManager 实例。
    static func broadcastEnrollStatus(_ event: EnrollEvent, current: Int, total: Int) {
        NotificationCenter.default.post(name: enrollStatusNotification, object: nil,
                                        userInfo: EnrollStatusPayload(event: event, current: current, total: total).userInfo)
    }

    /// 真机测试事件 tap（TestHooks 用）。无条件存在但只有 TEST_HOOKS 构建会设值。
    enum TestLinkEvent {
        case rx(Data)
        case connected(String)
        case disconnected(String)
    }
    var testEventTap: ((TestLinkEvent) -> Void)?

#if TEST_HOOKS
    // MARK: - Test hooks（只在 -DTEST_HOOKS 构建存在；见 TestHooks.swift）

    /// 字节原样写到 cmd 特征，绕过命令队列。用于打畸形包。
    func testRawWrite(_ data: Data) -> Bool {
        guard let c = cmdCharacteristic, let p = peripheral else { return false }
        queue.async { p.writeValue(data, for: c, type: .withResponse) }
        return true
    }
    func testSendCommand(_ command: ImmurokCommand, payload: [UInt8],
                         timeout: TimeInterval, completion: @escaping (Data?) -> Void) {
        sendCommand(command, payload: payload, timeout: timeout, completion: completion)
    }
    var testCommandInFlight: Bool { commandInFlight }
    var testIsConnected: Bool { deviceState.isConnected }
    var testFirmwareVersion: String? { firmwareVersion }
#endif

    // MARK: - Private Properties

    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var cmdCharacteristic: CBCharacteristic?
    private var rspCharacteristic: CBCharacteristic?
    private var otaCharacteristic: CBCharacteristic?

    private var responseCallback: ((Data?) -> Void)?
    private var commandGeneration: UInt = 0  // Increments per sendCommand, used to scope timeouts
    private var pendingGate: PendingFingerprintGate? {
        didSet {
            // A completed or interrupted WAIT_FP can leave a finger on the sensor.
            // A sign operation running on an existing grant never waited for one.
            if pendingGate == nil, oldValue?.awaitingTouch == true { legacyTouch.record() }
        }
    }
    private var gateGeneration: UInt = 0  // Invalidates timeouts from previous gates

    // Pair-button state machine. Set after PAIR_INIT returns WAIT_BUTTON
    // and the device is waiting for the user to physically press its button.
    // Two later inputs end this state:
    //   1) device sends 0x34 (timeout/cancel) → invoke completion(.failed)
    //   2) device sends 0x30 + 33B pubkey      → continue ECDH (PAIR_CONFIRM)
    private var pendingPairButton: ((Result<Data, PairFailureReason>) -> Void)?
    private var pendingPairButtonGeneration: UInt = 0
    private var fpFailureCount = 0  // FP_NOT_MATCH counter, max 2 then deny
    // OTA writes can have short gaps with neither callback installed.
    private var otaQuietUntil = DispatchTime.now()
    private var otaReadCallback: ((Data?) -> Void)?
    private var otaWriteReadyCallback: ((Bool) -> Void)?
    private var rssiCompletions: [(Int?) -> Void] = []  // 等 didReadRSSI 的回调（BLE 队列）
    private var reconnectTimer: DispatchSourceTimer?
    private var sleepActivity: NSObjectProtocol?
    /// 最近一次从设备读到的固件版本，断链后仍保留，供熄屏时决定要不要挡睡眠。
    private static let lastFirmwareVersionKey = "immurok.lastFirmwareVersion"
    private var displaySleeping = false
    private var reconnectPolicy = DeviceReconnectPolicy()
    private var verifyingCandidate = false
    private var connectingStartTime: TimeInterval?
    private static let connectingTimeout: TimeInterval = 10
    // Log once per disconnected episode, even on an extended absence.
    private var searchLoggedThisEpisode = false

    private let queue = DispatchQueue(label: "com.immurok.ble", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()

    // Command queue — serializes BLE command/response pairs
    private var commandInFlight = false
    // Opcode of the in-flight command. Used by the 0x11 enrollment-status
    // handler to decide whether to hijack `responseCallback` — only the
    // very first status frame after ENROLL_START is meant to complete the
    // command's pending callback (device doesn't send a separate OK ack
    // for ENROLL_START). For ANY other in-flight command, the device's
    // enrollment keep-alive [0x11, WAITING, ...] frames must NOT touch
    // the callback; the wrong command would otherwise be "completed" with
    // bogus data and report success.
    private var currentCommand: ImmurokCommand?
    private var commandQueue: [(command: ImmurokCommand, owner: DeviceActivityCoordinator.Token?, payload: [UInt8], timeout: TimeInterval, completion: (Data?) -> Void)] = []

    private var isOnBLEQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) == true
    }

    // MARK: - Initialization

    override init() {
        super.init()
        queue.setSpecific(key: queueKey, value: true)
        centralManager = CBCentralManager(delegate: self, queue: queue)
        setupDisplayNotifications()
    }

    private func setupDisplayNotifications() {
        DispatchQueue.main.async {
            let nc = NSWorkspace.shared.notificationCenter

            // Screen sleep/wake controls reconnect behavior
            nc.addObserver(self, selector: #selector(self.onScreenDidSleep),
                           name: NSWorkspace.screensDidSleepNotification, object: nil)
            nc.addObserver(self, selector: #selector(self.onScreenDidWake),
                           name: NSWorkspace.screensDidWakeNotification, object: nil)

        }
    }

    @objc private func onScreenDidSleep() {
        NSLog("BLEManager: Screen did sleep")
        Task { @MainActor in LogManager.shared.log("Screen sleep") }
        queue.async {
            self.displaySleeping = true
            self.stopReconnectTimer()
        }
        // 旧固件（< 1.9.2）每 30 分钟的电量通知会把睡眠中的 Mac 唤醒并点亮屏幕，
        // 只能让系统不进空闲睡眠来回避；新固件不再通知，放系统正常睡眠。
        // 主机睡眠时 BLE 链路并不断开，指纹触摸仍能唤醒。
        // firmwareVersion 断链时会清空，所以用落盘的最近一次版本来判断。
        let firmware = UserDefaults.standard.string(forKey: Self.lastFirmwareVersionKey)
        let hold = SleepAssertionPolicy.shouldHold(firmware: firmware)
        Task { @MainActor in
            LogManager.shared.log("Sleep assertion: \(hold ? "held" : "not needed") (fw=\(firmware ?? "none"))")
        }
        if hold, sleepActivity == nil {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: .idleSystemSleepDisabled,
                reason: "Old firmware wakes the Mac every 30 min during sleep")
        }
    }

    @objc private func onScreenDidWake() {
        NSLog("BLEManager: Screen did wake (deviceState.isConnected=%d, verified=%d)",
              deviceState.isConnected ? 1 : 0, isDeviceVerified ? 1 : 0)
        Task { @MainActor in LogManager.shared.log("Screen wake") }
        if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
        queue.async { [weak self] in
            guard let self = self else { return }
            self.displaySleeping = false
            self.restartSearch()
        }
    }

    // MARK: - Public Methods

    func connect() {
        queue.async { [weak self] in self?.restartSearch() }
    }

    private func restartSearch() {
        guard !deviceState.isConnected else { return }
        reconnectPolicy.restart()
        doConnect()
    }

    private func doConnect() {
        guard centralManager.state == .poweredOn, !displaySleeping,
              !deviceState.isConnected, !verifyingCandidate else { return }
        stopReconnectTimer()
        let now = ProcessInfo.processInfo.systemUptime
        if let start = connectingStartTime, let peripheral {
            let remaining = Self.connectingTimeout - (now - start)
            if remaining > 0 {
                scheduleReconnect(after: remaining)
            } else {
                discardCandidate(peripheral)
            }
            return
        }

        if !searchLoggedThisEpisode {
            searchLoggedThisEpisode = true
            Task { @MainActor in LogManager.shared.log("BLE: searching for connected devices...") }
        }

        // macOS owns the HID connection. Never start a scan or reconnect a
        // device that has switched hosts. Names are optional display data.
        let devices = centralManager.retrieveConnectedPeripherals(withServices: [IMMUROK_SERVICE_UUID])
        let ids = devices.map { $0.identifier }
        let preferred = devices.isEmpty ? nil : ImmurokSecurity.shared.verifiedDeviceID
        guard let id = reconnectPolicy.next(in: ids, preferred: preferred, now: now),
              let candidate = devices.first(where: { $0.identifier == id }) else {
            scheduleReconnect(after: reconnectPolicy.nextDelay(in: ids, now: now))
            return
        }

        deviceState = .connecting
        connectingStartTime = now
        peripheral = candidate
        candidate.delegate = self
        centralManager.connect(candidate, options: nil)
        scheduleReconnect(after: Self.connectingTimeout)
    }

    /// Drop only our GATT client. Do not publish a failed candidate as a
    /// connected device or tear down the user's verified pairing.
    private func discardCandidate(_ candidate: CBPeripheral, identityMismatch: Bool = false) {
        guard candidate === peripheral, deviceState == .connecting else { return }
        reconnectPolicy.failed(candidate.identifier, identityMismatch: identityMismatch,
                               now: ProcessInfo.processInfo.systemUptime)
        peripheral = nil
        candidate.delegate = nil
        connectingStartTime = nil
        verifyingCandidate = false
        deviceState = .disconnected
        cmdCharacteristic = nil
        rspCharacteristic = nil
        otaCharacteristic = nil
        if candidate.state == .connected || candidate.state == .connecting {
            centralManager.cancelPeripheralConnection(candidate)
        }
        if currentCommand == .challenge {
            commandGeneration &+= 1
            responseCallback = nil
            commandInFlight = false
            currentCommand = nil
        }
        // Try the remaining candidates on the next queue turn. A miss
        // schedules a bounded backoff instead of recursively connecting.
        scheduleReconnect(after: 0)
    }

    func disconnect() {
        if let peripheral = peripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    private var cancelledOwner: DeviceActivityCoordinator.Token?

    /// WAIT_FP holds the command queue. Release that hold before sending
    /// cancellation, and only for the request that owns it.
    func cancelGateAndRelease(owner: DeviceActivityCoordinator.Token) {
        queue.async {
            guard self.deviceState.isConnected, DeviceActivityCoordinator.shared.currentToken == owner else { return }
            self.cancelledOwner = owner
            if self.authStarting || self.fingerprintResultCompletion != nil {
                guard self.authOwner == owner else { return }
                self.cancelCurrentUnlock()
                return
            }
            if let gate = self.pendingGate,
               gate.acceptsCancellation(from: owner, current: DeviceActivityCoordinator.shared.currentToken) {
                self.cancelPendingGate()
            } else if self.enrollment == owner, self.enrollmentTimeout != nil {
                // The device can start collection just before the UI processes
                // the gate result. A dismissal in this gap still cancels it.
                self.cancelEnrollment(owner: owner)
            }
        }
    }

    /// Called on the BLE queue. A stale timeout must not cancel a later
    /// request or drain normal traffic ahead of the device cancellation.
    private func cancelPendingGate() {
        guard let gate = pendingGate else { return }
        gateGeneration &+= 1
        pendingGate = nil
        commandInFlight = false
        currentCommand = nil
        let generation = ApprovalCooldown.shared.generation
        let previous = cleanupState
        setCleanup(.inFlight)
        gate.cancel(send: { command, receive in
            guard generation == ApprovalCooldown.shared.generation, self.deviceState.isConnected else {
                receive(nil)
                return
            }
            self.sendCommand(command, completion: receive)
        }) { response in
            if generation == ApprovalCooldown.shared.generation, self.deviceState.isConnected {
                if response == Data([0]) {
                    self.setCleanup(.idle)
                } else if response == Data([0xFD]), gate.command != .enrollStart {
                    ApprovalCooldown.shared.revokeDevice()
                    self.cleanupBusy(previous: previous, requiresBarrier: true)
                } else {
                    // This gate is no longer owned by the caller. Do not hand the
                    // device to a successor until cancellation is confirmed.
                    self.blockAndReconnect()
                }
            }
            gate.reply(nil)
        }
    }

    /// Resolve a cancelled wait after the device barrier or recovery attempt.
    func cancelUnlock(owner: DeviceActivityCoordinator.Token) {
        queue.async {
            guard self.authOwner == owner else { return }
            self.cancelCurrentUnlock()
        }
    }

    private func cancelCurrentUnlock() {
        if authStarting {
            legacyTouch.record()
            authCancelled = true
        } else if fingerprintResultCompletion != nil {
            finishAuth(.cancelled, cancel: true)
        }
    }

    /// 开关设备的指纹诊断模式。开着的时候要每 20 秒左右重发一次续期
    ///（设备侧 60 秒自动失效，App 崩溃也不会把触摸解锁永久关掉）。
    /// completion 在主线程回调：设备接受了返回 true；旧固件不认这条命令返回 false。
    func setFingerprintDiag(_ on: Bool, completion: ((Bool) -> Void)? = nil) {
        guard deviceState.isConnected else {
            queue.async { [weak self] in if !on { self?.fpDiagActive = false } }
            DispatchQueue.main.async { completion?(false) }
            return
        }
        // 关的时候先停收，开的时候等设备确认再收。
        if !on { queue.async { [weak self] in self?.fpDiagActive = false } }
        sendCommand(.fpDiag, payload: [on ? 1 : 0]) { [weak self] response in
            let ok = response?.first == ImmurokStatus.ok.rawValue && response?.count == 1
            if on { self?.fpDiagActive = ok }
            DispatchQueue.main.async { completion?(ok) }
        }
    }

    func requestUnlock(owner: DeviceActivityCoordinator.Token, timeout: TimeInterval = 30, completion: @escaping (Bool) -> Void) {
        startAuth(owner: owner, fresh: false, timeout: timeout) { completion($0 == .approved) }
    }

    static func supportsRevoke(_ version: String?) -> Bool? {
        guard let parts = version?.split(separator: ".").prefix(3).compactMap({ Int($0) }),
              parts.count == 3 else { return nil }
        return !parts.lexicographicallyPrecedes([1, 9, 7])
    }

    private let cleanupLock = NSLock()
    private var cleanupState: AuthorizationCleanup = .idle
    var isCleaningUpAuthorization: Bool {
        cleanupLock.lock(); defer { cleanupLock.unlock() }
        return cleanupState != .idle
    }
    private func setCleanup(_ value: AuthorizationCleanup) {
        cleanupLock.lock(); defer { cleanupLock.unlock() }
        cleanupState = value
    }

    // Socket workers observe readiness. The BLE queue owns transitions and recovery.
    let readiness = AuthorizationReadiness()
    // Preserve recent activity across a quick reconnect. No grants live here.
    private var legacyTouch = LegacyTouchGuard()
    private var authBlocked = false
    private var enrollment: DeviceActivityCoordinator.Token?
    private var enrollmentTimeout: DispatchWorkItem?
    private var statusWaiters: [(DeviceStatus?) -> Void] = []

    private func finishEnrollment() {
        enrollmentTimeout?.cancel()
        enrollmentTimeout = nil
        if let token = enrollment {
            enrollment = nil
            DeviceActivityCoordinator.shared.end(token)
        }
    }

    private func verifiedConnection() {
        isDeviceVerified = true
        readiness.update(.verified)
        let generation = ApprovalCooldown.shared.generation
        getDeviceStatus { [weak self] _ in
            guard let self, self.deviceState.isConnected, self.isDeviceVerified,
                  generation == ApprovalCooldown.shared.generation else { return }
            if self.readiness.capability == nil {
                self.getDeviceStatus { [weak self] _ in
                    guard let self, generation == ApprovalCooldown.shared.generation else { return }
                    self.readiness.capabilitiesUnavailable()
                }
            }
        }
    }

    private func afterReady(_ work: @escaping (Bool) -> Void) {
        if readiness.capability != nil { work(true); return }
        let generation = ApprovalCooldown.shared.generation
        DispatchQueue.global(qos: .userInitiated).async {
            let ready = self.readiness.wait() != nil
            self.queue.async {
                work(ready && generation == ApprovalCooldown.shared.generation && self.readiness.capability != nil)
            }
        }
    }
    private var authOwner: DeviceActivityCoordinator.Token?
    private var authStarting = false
    private var authCancelled = false
    private var fingerprintResultCompletion: ((AuthorizationResult) -> Void)?
    private var fingerprintTimeoutWorkItem: DispatchWorkItem?
    private var authDeadline = DispatchTime.now()

    func requestFreshUnlock(owner: DeviceActivityCoordinator.Token, timeout: TimeInterval = 25, completion: @escaping (Bool) -> Void) {
        startAuth(owner: owner, fresh: true, timeout: timeout) { result in
            if result == .approved { ApprovalCooldown.shared.end() }
            completion(result == .approved)
        }
    }

    func requestDecision(owner: DeviceActivityCoordinator.Token, timeout: TimeInterval, generation: UUID,
                         confirmed: Bool, completion: @escaping (AuthorizationResult) -> Void) {
        startAuth(owner: owner, fresh: true, timeout: timeout, generation: generation,
                  checkRecentTouch: !confirmed, completion: completion)
    }

    /// Caller owns the device for the entire operation, including cleanup.
    func resetAuthorization(generation: UUID, boundary: KeystoreBatch.Boundary, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard generation == ApprovalCooldown.shared.generation,
                  !self.authStarting, self.fingerprintResultCompletion == nil,
                  self.cleanupState.canStart else { completion(false); return }
            self.afterReady { ready in
                guard ready, generation == ApprovalCooldown.shared.generation else { completion(false); return }
                self.revoke(cleanup: boundary.requiresCleanup) { completion($0 == .approved) }
            }
        }
    }

    private func blockAndReconnect() {
        authBlocked = true
        setCleanup(.blocked)
        readiness.update(.blocked)
        disconnect()
    }

    private func cleanupBusy(previous: AuthorizationCleanup, requiresBarrier: Bool, backgroundRetry: Bool = false) {
        let state = previous.afterBusy(requiresBarrier: requiresBarrier, backgroundRetry: backgroundRetry)
        setCleanup(state)
        if state == .blocked {
            blockAndReconnect()
        } else if state != previous, let delay = state.retryDelay {
            retryCleanup(state, generation: ApprovalCooldown.shared.generation, delay: delay)
        }
    }

    private func retryCleanup(_ ticket: AuthorizationCleanup, generation: UUID, delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.deviceState.isConnected,
                  generation == ApprovalCooldown.shared.generation else { return }
            // An early foreground attempt can still be awaiting its ACK when
            // this timer fires. Keep the timer until the result is known.
            if self.cleanupState == .inFlight {
                self.retryCleanup(ticket, generation: generation, delay: 2)
                return
            }
            guard !self.authBlocked, self.cleanupState.shouldRetry(ticket: ticket, generation: generation,
                                                                  current: ApprovalCooldown.shared.generation) else { return }
            // Never enqueue a delayed revoke behind a live operation. A batch
            // may have gaps between writes but owns the device throughout.
            guard !self.commandInFlight, !self.authStarting, self.enrollment == nil,
                  self.fingerprintResultCompletion == nil, self.pendingGate == nil,
                  self.otaReadCallback == nil,
                  self.otaWriteReadyCallback == nil, DispatchTime.now() >= self.otaQuietUntil,
                  self.readiness.capability != nil,
                  let token = DeviceActivityCoordinator.shared.tryBegin(.auth) else {
                self.retryCleanup(ticket, generation: generation, delay: 2)
                return
            }
            self.revoke(cleanup: true, backgroundRetry: true) { _ in DeviceActivityCoordinator.shared.end(token) }
        }
    }

    private func revoke(cleanup: Bool = false, backgroundRetry: Bool = false,
                        _ completion: @escaping (AuthorizationResult) -> Void) {
        ApprovalCooldown.shared.revokeDevice()
        guard deviceState.isConnected, isDeviceVerified, !authBlocked, cleanupState.canStart,
              let modern = readiness.capability else { completion(.unavailable); return }
        let generation = ApprovalCooldown.shared.generation
        let previous = cleanupState
        setCleanup(.inFlight)
        Revocation.run(modern: modern, current: {
            self.deviceState.isConnected && generation == ApprovalCooldown.shared.generation
        }, send: { retrying, receive in
            if retrying { self.authBlocked = true }
            self.sendCommand(modern ? .authRevoke : .gateCancel, completion: receive)
        }, finish: { action, recovered in
            switch action {
            case .cleared:
                self.authBlocked = false
                self.setCleanup(.idle)
                completion(recovered ? .unavailable : .approved)
            case .busy:
                self.cleanupBusy(previous: previous, requiresBarrier: cleanup, backgroundRetry: backgroundRetry)
                completion(.busy)
            case .incompatible, .reconnect, .retry:
                self.authBlocked = true
                self.setCleanup(.blocked)
                self.readiness.update(.blocked)
                if action == .incompatible {
                    NSLog("BLEManager: authorization protocol mismatch")
                } else {
                    NSLog("BLEManager: authorization state lost, reconnecting")
                    self.disconnect()
                }
                completion(.unavailable)
            case nil:
                completion(.unavailable)
            }
        })
    }

    private func startAuth(owner: DeviceActivityCoordinator.Token, fresh: Bool, timeout: TimeInterval, generation: UUID = ApprovalCooldown.shared.generation,
                           checkRecentTouch: Bool = false,
                           completion: @escaping (AuthorizationResult) -> Void) {
        let deadline = DispatchTime.now() + min(25, max(0, timeout))
        queue.async {
            guard generation == ApprovalCooldown.shared.generation, self.deviceState.isConnected,
                  !self.authBlocked, self.cleanupState.canStart, !self.authStarting, self.enrollment == nil, self.fingerprintResultCompletion == nil else {
                completion(.unavailable)
                return
            }
            guard owner == DeviceActivityCoordinator.shared.currentToken,
                  owner != self.cancelledOwner else { completion(.cancelled); return }
            self.authOwner = owner
            self.authStarting = true
            self.authCancelled = false
            // Check on the BLE queue, including any match that arrived while
            // cancelling a previous gate. The socket worker owns the HUD wait.
            func pauseForConfirmation() -> Bool {
                guard checkRecentTouch, let modern = self.readiness.capability,
                      let until = self.legacyTouch.confirmationDeadline(modern: modern) else { return false }
                self.authStarting = false
                completion(.needsConfirmation(until: until))
                return true
            }
            func arm(_ result: AuthorizationResult) {
                guard generation == ApprovalCooldown.shared.generation else { completion(.unavailable); return }
                guard result == .approved, !self.authCancelled, DeviceActivityCoordinator.shared.currentToken == owner,
                      DispatchTime.now() < deadline else {
                    self.authStarting = false
                    completion(result != .approved ? result : (self.authCancelled ? .cancelled : .timedOut))
                    return
                }
                guard !pauseForConfirmation() else { return }
                self.sendCommand(.authRequest, owner: owner) { response in
                    guard generation == ApprovalCooldown.shared.generation else { completion(.unavailable); return }
                    self.authStarting = false
                    guard response == Data([ImmurokStatus.waitFingerprint.rawValue]),
                          !self.authCancelled, DeviceActivityCoordinator.shared.currentToken == owner,
                          DispatchTime.now() < deadline else {
                        self.legacyTouch.record()
                        let failure: AuthorizationResult = self.authCancelled ? .cancelled :
                            (DispatchTime.now() >= deadline ? .timedOut : .unavailable)
                        if self.deviceState.isConnected {
                            self.revoke(cleanup: true) { _ in completion(failure) }
                        } else { completion(.unavailable) }
                        return
                    }
                    self.fpFailureCount = 0
                    self.authDeadline = deadline
                    self.fingerprintResultCompletion = completion
                    let timer = DispatchWorkItem { [weak self] in
                        guard let self, generation == ApprovalCooldown.shared.generation,
                              self.authDeadline == deadline else { return }
                        self.finishAuth(.timedOut, cancel: true)
                    }
                    self.fingerprintTimeoutWorkItem = timer
                    self.queue.asyncAfter(deadline: deadline, execute: timer)
                }
            }
            self.afterReady { ready in
                guard ready, !self.authCancelled, generation == ApprovalCooldown.shared.generation else {
                    arm(.unavailable)
                    return
                }
                guard !pauseForConfirmation() else { return }
                if fresh || self.isCleaningUpAuthorization { self.revoke(arm) } else { arm(.approved) }
            }
        }
    }

    private func finishAuth(_ result: AuthorizationResult, cancel: Bool = false) {
        guard let callback = fingerprintResultCompletion else { return }
        // Even a cancellation or timeout can overlap a physical touch.
        legacyTouch.record()
        fingerprintResultCompletion = nil
        fingerprintTimeoutWorkItem?.cancel()
        fingerprintTimeoutWorkItem = nil
        let late = result == .approved && DispatchTime.now() >= authDeadline
        commandInFlight = false
        currentCommand = nil
        if cancel || late {
            revoke(cleanup: true) { _ in callback(late ? .timedOut : result) }
        } else {
            callback(result)
        }
        if !commandInFlight { dequeueNext() }
    }

    /// Request OTP computation on device (sends timestamp, device does HMAC-SHA1 + TOTP after FP)
    func requestOTP(owner: DeviceActivityCoordinator.Token, idx: UInt8, completion: @escaping (String?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        let ts = UInt32(Date().timeIntervalSince1970)
        let payload: [UInt8] = [
            idx,
            UInt8(ts & 0xFF),
            UInt8((ts >> 8) & 0xFF),
            UInt8((ts >> 16) & 0xFF),
            UInt8((ts >> 24) & 0xFF)
        ]

        sendCommand(.keyOTPGet, owner: owner, payload: payload) { [weak self] response in
            guard let self = self, let response = response, response.count >= 1 else {
                completion(nil)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue && response.count >= 7 {
                // Direct result (no fingerprints enrolled)
                completion(String(data: response[1..<7], encoding: .ascii))
            } else if status == ImmurokStatus.waitFingerprint.rawValue {
                // Wait for FP gate data result
                self.armGate(owner: owner, command: .keyOTPGet) { data in
                    guard let data = data, data.count >= 7,
                          data[0] == ImmurokStatus.ok.rawValue else {
                        completion(nil)
                        return
                    }
                    completion(String(data: data[1..<7], encoding: .ascii))
                }
                // Same hook sshSign fires: lets CLISocketServer raise the
                // agent overlay only when a real touch is needed.
                self.onFingerprintGateRequired?()
            } else {
                completion(nil)
            }
        }
    }

    /// Get device status (simple OK check)
    func getStatus(completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected else {
            completion(false)
            return
        }

        sendCommand(.getStatus) { response in
            guard let response = response, response.count >= 1 else {
                NSLog("BLEManager: Invalid status response")
                completion(false)
                return
            }

            if response[0] == ImmurokStatus.ok.rawValue {
                NSLog("BLEManager: Status OK")
                completion(true)
            } else {
                completion(false)
            }
        }
    }

    /// Start fingerprint enrollment
    func startEnrollment(slotId: UInt8, owner token: DeviceActivityCoordinator.Token,
                         completion: @escaping (Bool) -> Void) {
        guard token.activity == .enrollment else { completion(false); return }
        queue.async {
            guard self.deviceState.isConnected, !self.authBlocked, !self.authStarting, !self.isCleaningUpAuthorization,
                  self.fingerprintResultCompletion == nil,
                  DeviceActivityCoordinator.shared.currentToken == token, self.cancelledOwner != token else {
                DeviceActivityCoordinator.shared.end(token)
                completion(false)
                return
            }
            self.enrollment = token
            ApprovalCooldown.shared.end()
            self.beginEnrollment(slotId: slotId, owner: token) { started in
                if started, self.cancelledOwner == token {
                    self.cancelEnrollment(owner: token) { _ in completion(false) }
                    return
                }
                if started {
                    // Preserve the device slot through collection. A missing final
                    // enrollment notification must not strand every other request.
                    let generation = ApprovalCooldown.shared.generation
                    let timeout = DispatchWorkItem { [weak self] in
                        guard let self, self.enrollment == token,
                              generation == ApprovalCooldown.shared.generation else { return }
                        self.cancelEnrollment(owner: token)
                    }
                    self.enrollmentTimeout = timeout
                    self.queue.asyncAfter(deadline: .now() + 130, execute: timeout)
                } else { self.finishEnrollment() }
                completion(started)
            }
        }
    }

    private func beginEnrollment(slotId: UInt8, owner: DeviceActivityCoordinator.Token, completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected else {
            NSLog("BLEManager: Not connected")
            completion(false)
            return
        }

        NSLog("BLEManager: Starting enrollment for slot %d", slotId)
        sendCommand(.enrollStart, owner: owner, payload: [slotId]) { [weak self] response in
            guard let response = response, response.count >= 1 else {
                NSLog("BLEManager: No enrollment response")
                completion(false)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue {
                NSLog("BLEManager: Enrollment started")
                completion(true)
            } else if status == ImmurokStatus.waitFingerprint.rawValue {
                NSLog("BLEManager: Enrollment waiting for FP gate")
                self?.armGate(owner: owner, command: .enrollStart) { completion($0?.first == 0) }
                BLEManager.notifyGateRequired(owner: owner)
            } else {
                NSLog("BLEManager: Enrollment failed: 0x%02x", status)
                completion(false)
            }
        }
    }

    /// Cancel active enrollment on device
    func cancelEnrollment(owner: DeviceActivityCoordinator.Token, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            guard self.deviceState.isConnected, self.enrollment == owner else {
                completion?(false)
                return
            }
            self.sendCommand(.enrollCancel, owner: owner) { response in
                guard self.enrollment == owner else { completion?(false); return }
                let cancelled = response == Data([ImmurokStatus.ok.rawValue])
                if !cancelled, self.deviceState.isConnected {
                    self.blockAndReconnect()
                }
                self.finishEnrollment()
                completion?(cancelled)
            }
        }
    }

    /// Delete fingerprint
    func deleteFingerprint(slotId: UInt8, owner: DeviceActivityCoordinator.Token,
                           completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected, DeviceActivityCoordinator.shared.currentToken == owner else {
            NSLog("BLEManager: Not connected")
            completion(false)
            return
        }

        NSLog("BLEManager: Deleting fingerprint slot %d", slotId)
        sendCommand(.deleteFP, owner: owner, payload: [slotId]) { [weak self] response in
            guard let response = response, response.count >= 1 else {
                NSLog("BLEManager: No delete response")
                completion(false)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue {
                NSLog("BLEManager: Delete succeeded")
                completion(true)
            } else if status == ImmurokStatus.waitFingerprint.rawValue {
                NSLog("BLEManager: Delete waiting for FP gate")
                self?.armGate(owner: owner, command: .deleteFP) { completion($0?.first == 0) }
                BLEManager.notifyGateRequired(owner: owner)
            } else {
                NSLog("BLEManager: Delete failed: 0x%02x", status)
                completion(false)
            }
        }
    }

    /// Start ECDH pairing with device. The device requires the user to
    /// physically press its button to confirm; UI should listen to
    /// onPairWaitButton / onPairButtonConfirmed for status updates.
    /// 槽 2 登记用的 PIN。非 nil 时，PAIR_CONFIRM 之后追加 SLOT_PAIR + proof，
    /// 且只有设备那边 proof + 指纹都过了才算配对成功 —— 本机的 shared_key
    /// 也要等到那时才写进 Keychain，否则会出现「主机 2 以为配好了、设备
    /// 其实没写槽 2」的状态分裂。
    func startPairing(completion: @escaping (PairFailureReason?) -> Void) {
        startPairingAttempt(retries: 3, completion: completion)
    }

    private func startPairingAttempt(retries: Int, completion: @escaping (PairFailureReason?) -> Void) {
        guard deviceState.isConnected else {
            completion(.generic)
            return
        }

        NSLog("BLEManager: Starting ECDH pairing (retries left: %d)...", retries)

        // PAIR_INIT now returns WAIT_BUTTON immediately; the actual 33B
        // device pubkey arrives later as a notification after the user
        // presses the device button. Use a short timeout for the WAIT_BUTTON
        // ack (5s) — the long wait is handled by pendingPairButton.
        sendCommand(.pairInit, timeout: 5.0) { [weak self] response in
            guard let self = self, let response = response, response.count >= 1 else {
                NSLog("BLEManager: PAIR_INIT no response")
                completion(.generic)
                return
            }

            // 0xE1 = BLE connection params inadequate for ECC — auto-retry
            if response[0] == 0xE1 {
                self.retryAfterLinkParams(retries: retries, completion: completion)
                return
            }

            guard response.count >= 2, response[0] == ImmurokCommand.pairInit.rawValue else {
                NSLog("BLEManager: PAIR_INIT unexpected response: 0x%02x", response[0])
                completion(.generic)
                return
            }

            // Two-byte error / status response
            if response.count == 2 {
                let code = response[1]
                if code == ImmurokStatus.errNeedsReset.rawValue {
                    NSLog("BLEManager: PAIR_INIT rejected: device still has fingerprints")
                    completion(.needsReset)
                    return
                }
                if code == ImmurokStatus.errWaitButton.rawValue {
                    NSLog("BLEManager: PAIR_INIT accepted, waiting for device button...")
                    DispatchQueue.main.async { [weak self] in
                        self?.onPairWaitButton?()
                    }
                    self.startPairButtonWait(retries: retries, completion: completion)
                    return
                }
                NSLog("BLEManager: PAIR_INIT error: 0x%02x", code)
                completion(.generic)
                return
            }

            // Legacy/no-button-required path: [0x30][33B pubkey]
            if response.count >= 34 {
                self.continuePairing(devicePubKey: response[1..<34], completion: completion)
            } else {
                completion(.generic)
            }
        }
    }

    /// Shared handling for the device rejecting ECDH with 0xE1 (BLE connection
    /// params inadequate). The rejection can arrive either as the direct
    /// PAIR_INIT response or — because the device only runs ECDH after the
    /// button press — as a bare 1-byte notification during the button wait.
    private func retryAfterLinkParams(retries: Int,
                                      completion: @escaping (PairFailureReason?) -> Void) {
        guard retries > 0 else {
            NSLog("BLEManager: PAIR_INIT failed after retries (BLE params not accepted)")
            Task { @MainActor in
                LogManager.shared.log("Pairing failed: BLE connection params inadequate for ECDH")
            }
            completion(.linkParams)
            return
        }
        NSLog("BLEManager: PAIR_INIT rejected (link params), retrying in 5s...")
        Task { @MainActor in
            LogManager.shared.log("Pairing rejected (BLE params), retrying…")
        }
        queue.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            self?.startPairingAttempt(retries: retries - 1, completion: completion)
        }
    }

    /// Install the pair-button waiter. Resolves when device sends:
    ///   - [0x30][33B pubkey] — button pressed, ECDH done → continue PAIR_CONFIRM
    ///   - [0x34, 0x00] timeout, [0x34, 0x02] cancel → fail with reason
    ///   - [0xE1] — button was pressed but the device refused to run ECDH
    ///     because the BLE connection params were inadequate → retry
    /// Outer 45s safety timeout: 30s button window + ~5s ECC + headroom.
    private func startPairButtonWait(retries: Int,
                                     completion: @escaping (PairFailureReason?) -> Void) {
        pendingPairButtonGeneration &+= 1
        let myGen = pendingPairButtonGeneration
        pendingPairButton = { [weak self] result in
            guard let self = self else { return }
            self.pendingPairButton = nil
            switch result {
            case .success(let pubkey):
                self.continuePairing(devicePubKey: pubkey, completion: completion)
            case .failure(.linkParams):
                self.retryAfterLinkParams(retries: retries, completion: completion)
            case .failure(let reason):
                completion(reason)
            }
        }
        queue.asyncAfter(deadline: .now() + 45.0) { [weak self] in
            guard let self = self, self.pendingPairButtonGeneration == myGen else { return }
            if let cb = self.pendingPairButton {
                NSLog("BLEManager: Pair button wait outer timeout (45s)")
                self.pendingPairButton = nil
                cb(.failure(.buttonTimeout))
            }
        }
    }

    private func continuePairing(devicePubKey: Data, completion: @escaping (PairFailureReason?) -> Void) {
        NSLog("BLEManager: Got device pubkey, sending PAIR_CONFIRM")
        let security = ImmurokSecurity.shared
        let appPubKey = security.startPairing()
        let payload = [UInt8](appPubKey)
        sendCommand(.pairConfirm, payload: payload, timeout: 8.0) { [weak self] response in
            guard let self = self else { return }
            guard let response = response, response.count >= 2,
                  response[0] == ImmurokCommand.pairConfirm.rawValue,
                  response[1] == ImmurokStatus.ok.rawValue else {
                NSLog("BLEManager: PAIR_CONFIRM failed")
                completion(.generic)
                return
            }
            let success = security.completePairing(deviceCompressedPubKey: Data(devicePubKey))
            NSLog("BLEManager: Pairing %@", success ? "succeeded" : "failed (App-side)")
            if success {
                if let id = self.peripheral?.identifier {
                    security.saveVerifiedDevice(uuid: id.uuidString)
                }
                self.verifiedConnection()
            }
            completion(success ? nil : .generic)
            DispatchQueue.main.async { [weak self] in
                self?.onPairingCompleted?(success)
            }
        }
    }

    /// Get fingerprint bitmap (which slots have fingerprints)
    /// Returns bitmap where bit N = 1 means slot N has a fingerprint
    // MARK: - 双主机槽位

    /// 槽位占用与当前活跃槽。响应 `[0x39][OK][bitmap][active]`。
    /// bit0 = 槽 1、bit1 = 槽 2。未配对时也可读 —— 新主机据此得知自己是第二台。
    func getSlotStatus(completion: @escaping (_ bitmap: UInt8, _ active: UInt8) -> Void) {
        guard deviceState.isConnected else { completion(0, 0); return }
        sendCommand(.slotStatus) { response in
            guard let r = response, r.count >= 4, r[1] == 0x00 else {
                completion(0, 0)
                return
            }
            completion(r[2], r[3])
        }
    }

    /// own 解绑结果。设备清掉本槽后**立即重启换地址**,所以「断开 / 无响应 /
    /// 超时」恰恰是成功信号(设备重启了),不能当失败。**只有明确收到
    /// NOT_PAIRED(0xF2)**——设备连着却因 active 槽不是本机把 SLOT_CLEAR 挡回
    /// ——才是真正的拒绝。2026-08-04 修:原来把重启断开当成 ok=false,误报
    /// "unpair failed"。
    enum OwnSlotClearResult {
        case cleared    // 3c 00,或断开/无响应(设备成功重启)
        case rejected   // 3c f2:active 槽不是本机,需先切回本机
    }

    /// 清除本主机所在的槽。设备成功后会重启（本槽密钥已失效）。
    func clearOwnSlot(completion: @escaping (OwnSlotClearResult) -> Void) {
        guard deviceState.isConnected else { completion(.cleared); return }
        sendCommand(.slotClear, timeout: 10.0) { response in
            if let r = response, r.count >= 2, r[1] == 0xF2 {
                completion(.rejected)   // 明确拒绝
            } else {
                completion(.cleared)    // 3c 00 / 断开 / 超时 = 设备已重启,成功
            }
        }
    }

    /// 清除**另一个**槽（解绑不在身边的那台主机）。
    ///
    /// 设备先回 1 字节 `0x11`(WAIT_FP) 再等指纹，指纹过后才回最终状态 ——
    /// 与 ENROLL_START / DELETE_FP 同一套门协议。必须走 pendingGate，
    /// 否则那条 1 字节的 WAIT_FP 会被当成畸形应答，用户先看到一个错误弹窗、
    /// 之后才被要求按指纹（2026-08-04 实机反馈）。
    ///
    /// 成功后设备不重启 —— 本槽密钥完好。
    func clearSlot(_ slot: UInt8, owner: DeviceActivityCoordinator.Token, completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected else { completion(false); return }
        sendCommand(.slotClear, owner: owner, payload: [slot]) { [weak self] response in
            guard let r = response, r.count >= 1 else { completion(false); return }
            if r[0] == ImmurokStatus.waitFingerprint.rawValue {
                NSLog("BLEManager: SLOT_CLEAR waiting for FP gate")
                self?.armGate(owner: owner, command: .slotClear) { completion($0?.first == 0) }
                BLEManager.notifyGateRequired(owner: owner)
                return
            }
            // 无门路径（清自己的槽）应答是 [0x3C][status]。
            completion(r.count >= 2 ? r[1] == 0x00 : r[0] == 0x00)
        }
    }

    func getFingerprintBitmap(completion: @escaping (UInt8?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        sendCommand(.fpList) { response in
            guard let response = response, response.count >= 2 else {
                NSLog("BLEManager: Invalid FP_LIST response")
                completion(nil)
                return
            }

            // response[0] = status, response[1] = bitmap (bit 0-4 for slots 0-4)
            if response[0] == ImmurokStatus.ok.rawValue {
                let bitmap = response[1]
                let count = (0..<5).filter { bitmap & (1 << $0) != 0 }.count
                NSLog("BLEManager: Fingerprint bitmap: 0x%02X (%d templates)", bitmap, count)
                completion(bitmap)
            } else {
                completion(nil)
            }
        }
    }

    /// Get fingerprint count (for backward compatibility)
    func getFingerprintCount(completion: @escaping (Int?) -> Void) {
        getFingerprintBitmap { bitmap in
            completion(bitmap.map { ($0 & 0x1f).nonzeroBitCount })
        }
    }

    struct DeviceStatus {
        let bitmap: UInt8
        let paired: Bool
        let battery: Int?
        let firmware: String?

        init?(response: Data?) {
            guard let response, response.count >= 3, response[0] == ImmurokStatus.ok.rawValue else { return nil }
            bitmap = response[1]
            paired = response[2] != 0
            battery = response.count >= 4 ? Int(response[3]) : nil
            if response.count >= 7 {
                let version = "\(response[4]).\(response[5]).\(response[6])"
                if response.count >= 9 {
                    let build = UInt16(response[7]) << 8 | UInt16(response[8])
                    firmware = version + "." + String(build, radix: 16)
                } else {
                    firmware = version
                }
            } else {
                firmware = nil
            }
        }
    }

    /// A missing response leaves the last known device state intact.
    func getDeviceStatus(completion: @escaping (DeviceStatus?) -> Void) {
        guard isOnBLEQueue else {
            queue.async { self.getDeviceStatus(completion: completion) }
            return
        }
        statusWaiters.append(completion)
        guard statusWaiters.count == 1 else { return }
        readStatus { result in
            let waiters = self.statusWaiters
            self.statusWaiters.removeAll()
            for waiter in waiters { waiter(result) }
        }
    }

    private func readStatus(completion: @escaping (DeviceStatus?) -> Void) {
        let generation = ApprovalCooldown.shared.generation
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        sendCommand(.getStatus) { [weak self] response in
            guard generation == ApprovalCooldown.shared.generation, let response, let status = DeviceStatus(response: response) else {
                completion(nil)
                return
            }

            if let version = status.firmware {
                self?.firmwareVersion = version
                if let self, self.isDeviceVerified, !self.authBlocked, self.readiness.capability == nil,
                   let modern = Self.supportsRevoke(version) {
                    self.readiness.update(.capable(modern: modern))
                    self.readiness.update(.ready(modern: modern))
                }
                UserDefaults.standard.set(version, forKey: Self.lastFirmwareVersionKey)
                DispatchQueue.main.async {
                    self?.onFirmwareVersionRead?(version)
                }
            }

            // Check for piggybacked pending FP match (byte 9 = separator, bytes 10+: 0x21 notification data)
            if response.count >= 21, response[10] == 0x21 {
                let matchData = Data(response[10..<21])  // [0x21][page_id:2B][hmac:8B]
                let (pageId, valid) = ImmurokSecurity.shared.verifyFingerprintMatch(data: matchData)
                if valid {
                    self?.legacyTouch.record()
                    NSLog("BLEManager: Pending FP match in GET_STATUS — page_id=%d", pageId)
                    Task { @MainActor in LogManager.shared.log("Pending FP match id=\(pageId)") }
                    self?.sendAck()
                    guard let self, !self.authStarting, !self.isCleaningUpAuthorization,
                          self.fingerprintResultCompletion == nil,
                          DeviceActivityCoordinator.shared.currentActivity == nil else {
                        completion(status)
                        return
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.onFingerprintMatch?(pageId)
                    }
                }
            }

            completion(status)
        }
    }

    /// Read raw battery voltage for calibration display.
    /// Returns (mV, percentage, adcRaw) or nil on failure.
    ///
    /// `forceFresh` controls whether the device runs an ADC re-measurement
    /// (firmware ≥ 1.3.8 honours the flag; older firmware always
    /// re-measures because it ignores the unknown payload byte):
    ///   - `true` (default) — force a fresh Batt_MeasLevel. Use for
    ///     user-initiated refresh ("click to refresh" needs to feel
    ///     responsive). Blocks ~500 ms on vbat_settle so caller sees a
    ///     2–3 s round-trip; timeout is 5 s to cover BLE queue slack.
    ///   - `false` — return whatever the firmware's own 5-min
    ///     BATT_PERIODIC_EVT cycle last cached. Use for periodic
    ///     background logging — adds zero ADC work on top of the
    ///     device's natural cadence. Round-trip ~100–200 ms; 2 s
    ///     timeout is plenty.
    func getBatteryRaw(forceFresh: Bool = true, completion: @escaping ((mv: Int, pct: Int, adc: Int)?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }
        let payload: [UInt8] = forceFresh ? [] : [0x01]
        let timeout: TimeInterval = forceFresh ? 5.0 : 2.0
        sendCommand(.getBattRaw, payload: payload, timeout: timeout) { response in
            guard let response = response, response.count >= 6,
                  response[0] == ImmurokStatus.ok.rawValue else {
                completion(nil)
                return
            }
            let mv = Int(response[1]) | (Int(response[2]) << 8)
            let pct = Int(response[3])
            let adc = Int(response[4]) | (Int(response[5]) << 8)
            completion((mv: mv, pct: pct, adc: adc))
        }
    }

    /// 链路层当前实际生效的连接参数（GET_CONN_PARAMS, 固件 1.7.2+）。
    /// 单位为 BLE 原生单位：interval ×1.25ms、latency 连接事件数、timeout ×10ms。
    struct ConnectionParams {
        let interval: UInt16
        let latency: UInt16
        let timeout: UInt16
        var intervalMs: Double { Double(interval) * 1.25 }
        var timeoutMs: Int { Int(timeout) * 10 }
        /// 空闲时的有效事件间隔（latency 允许外设连续跳过的极限）
        var effectiveIdleMs: Double { intervalMs * Double(latency + 1) }
    }

    /// 读取实际连接参数。响应 `[0x03][OK][interval:2 BE][latency:2 BE][timeout:2 BE]`。
    /// 旧固件（< 1.7.2）回 `[UNKNOWN_CMD]`，走 nil 分支。
    func getConnParams(completion: @escaping (ConnectionParams?) -> Void) {
        guard deviceState.isConnected else { completion(nil); return }
        sendCommand(.getConnParams, timeout: 3.0) { response in
            guard let r = response, r.count >= 8,
                  r[0] == ImmurokCommand.getConnParams.rawValue,
                  r[1] == ImmurokStatus.ok.rawValue else {
                completion(nil)
                return
            }
            completion(ConnectionParams(
                interval: (UInt16(r[2]) << 8) | UInt16(r[3]),
                latency: (UInt16(r[4]) << 8) | UInt16(r[5]),
                timeout: (UInt16(r[6]) << 8) | UInt16(r[7])))
        }
    }

    /// 读取当前连接的 RSSI（dBm）。走本机蓝牙控制器，不占设备命令通道，
    /// 所以可以在窗口显示期间按秒轮询。nil = 未连接 / 读取失败。
    /// completion 在 BLE 队列回调。
    func readRSSI(completion: @escaping (Int?) -> Void) {
        queue.async { [weak self] in
            guard let self, self.deviceState.isConnected, let p = self.peripheral else {
                completion(nil)
                return
            }
            self.rssiCompletions.append(completion)
            p.readRSSI()
        }
    }

    // MARK: - Keystore Methods

    /// Get entry count for a key category
    func getKeyCount(cat: KeystoreCategory, completion: @escaping (Int) -> Void) {
        getKeyCountAndChecksum(cat: cat) { count, _ in completion(count) }
    }

    /// Get entry count AND content digest for a key category.
    /// Firmware response (since FW 1.2.7): [OK][count:1B][checksum:4B LE]
    /// Older firmware returns [OK][count:1B] — checksum reported as 0 here, so
    /// any cached digest comparison treats it as "must refetch" (safe fallback).
    func getKeyCountAndChecksum(cat: KeystoreCategory,
                                 completion: @escaping (Int, UInt32) -> Void) {
        guard deviceState.isConnected else {
            completion(0, 0)
            return
        }

        sendCommand(.keyCount, payload: [cat.rawValue]) { response in
            guard let response = response, response.count >= 2,
                  response[0] == ImmurokStatus.ok.rawValue else {
                completion(0, 0)
                return
            }
            let count = Int(response[1])
            // 应答里不带命令码，迟到的别的应答（例如电量 [00 d4 0e …]）会被当成 KEY_COUNT，
            // 第二个字节被读成两百多条，随后逐条 KEY_READ 让设备连续收发近 30 秒。
            // 超过该类别容量的数量一定是错位应答，按读取失败处理。
            guard count <= cat.maxEntries else {
                let msg = "KEY_COUNT cat=\(cat.rawValue) implausible count=\(count) (max \(cat.maxEntries)), ignored"
                Task { @MainActor in LogManager.shared.log(msg) }
                completion(0, 0)
                return
            }
            var checksum: UInt32 = 0
            if response.count >= 6 {
                checksum = UInt32(response[2])
                       | (UInt32(response[3]) << 8)
                       | (UInt32(response[4]) << 16)
                       | (UInt32(response[5]) << 24)
            }
            completion(count, checksum)
        }
    }

    /// Fetch all entry names for a category (KEY_COUNT + KEY_READ chain, all on BLE queue)
    /// Keeps entire command chain on BLE callback thread — no MainActor hops between commands.
    func getKeyEntryNames(cat: KeystoreCategory,
                          progress: ((Int, Int) -> Void)? = nil,
                          completion: @escaping ([(index: Int, name: String)]) -> Void) {
        getKeyCount(cat: cat) { [weak self] count in
            guard let self = self, count > 0 else {
                completion([])
                return
            }
            progress?(0, count)
            self.chainReadNames(cat: cat, count: count, index: 0, result: [],
                                progress: progress, completion: completion)
        }
    }

    private func chainReadNames(cat: KeystoreCategory, count: Int, index: Int,
                                result: [(index: Int, name: String)],
                                progress: ((Int, Int) -> Void)?,
                                completion: @escaping ([(index: Int, name: String)]) -> Void) {
        guard index < count else {
            completion(result)
            return
        }
        readKeyEntryName(cat: cat, idx: UInt8(index)) { [weak self] name in
            var updated = result
            if let name = name {
                updated.append((index: index, name: name))
            }
            progress?(index + 1, count)
            self?.chainReadNames(cat: cat, count: count, index: index + 1,
                                 result: updated, progress: progress, completion: completion)
        }
    }

    /// Fetch entry names + service for OTP category (name at 0-15, service at 16-31)
    /// Single KEY_READ at offset 0 returns 59 bytes, covering both fields
    func getKeyEntryNamesAndService(cat: KeystoreCategory,
                                    progress: ((Int, Int) -> Void)? = nil,
                                    completion: @escaping ([(index: Int, name: String, service: String)]) -> Void) {
        getKeyCount(cat: cat) { [weak self] count in
            guard let self = self, count > 0 else {
                completion([])
                return
            }
            progress?(0, count)
            self.chainReadNamesAndService(cat: cat, count: count, index: 0, result: [],
                                          progress: progress, completion: completion)
        }
    }

    private func chainReadNamesAndService(cat: KeystoreCategory, count: Int, index: Int,
                                          result: [(index: Int, name: String, service: String)],
                                          progress: ((Int, Int) -> Void)?,
                                          completion: @escaping ([(index: Int, name: String, service: String)]) -> Void) {
        guard index < count else {
            completion(result)
            return
        }
        // KEY_READ at offset 0 returns up to 59 bytes — covers name(30) + service(30)
        sendCommand(.keyRead, payload: [cat.rawValue, UInt8(index), 0]) { [weak self] response in
            var updated = result
            if let response = response, response.count > 3,
               response[0] == ImmurokStatus.ok.rawValue {
                let chunk = response.subdata(in: 3..<response.count)
                let nameData = chunk.prefix(min(30, chunk.count))
                let name = String(data: nameData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                var service = ""
                if chunk.count > 30 {
                    let serviceData = chunk[30..<min(60, chunk.count)]
                    service = String(data: serviceData.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                }
                updated.append((index: index, name: name, service: service))
            }
            progress?(index + 1, count)
            self?.chainReadNamesAndService(cat: cat, count: count, index: index + 1,
                                           result: updated, progress: progress, completion: completion)
        }
    }

    /// Read the name field of a key entry via single KEY_READ.
    /// Name field size is per-category: SSH=16, OTP=30, API=32 — using a
    /// fixed 32 spilled into OTP's adjacent service field, which (when
    /// device padding is non-NUL) caused `findKeyIndex` to see a name
    /// longer than what `imk list` showed via the 30-byte read path,
    /// breaking exact-match lookups like `imk get imk://otp/eve+109`.
    func readKeyEntryName(cat: KeystoreCategory, idx: UInt8, completion: @escaping (String?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        let nameFieldSize: Int = {
            switch cat {
            case .ssh: return 16
            case .otp: return 30
            case .api: return 32
            }
        }()

        sendCommand(.keyRead, payload: [cat.rawValue, idx, 0]) { response in
            // Response: [OK][total_lo:1B][off:1B][data...<=59B]
            // total_lo may be 0 for 256B entries (uint8 truncation) — we only need data bytes
            guard let response = response, response.count > 3,
                  response[0] == ImmurokStatus.ok.rawValue else {
                completion(nil)
                return
            }

            let chunkData = response.subdata(in: 3..<response.count)
            let nameLen = min(nameFieldSize, chunkData.count)
            let nameData = chunkData.prefix(nameLen)
            let trimmed = nameData.prefix(while: { $0 != 0 })
            completion(String(data: trimmed, encoding: .utf8) ?? "")
        }
    }

    /// Read a key entry via chunked reads (59B per chunk)
    /// Uses device-reported readable size (total_lo from first response) to respect
    /// firmware-enforced read limits (e.g. SSH private key area is masked).
    func readKeyEntry(cat: KeystoreCategory, idx: UInt8, onExpired: (() -> Void)? = nil, completion: @escaping (Data?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        var accumulated = Data()
        var readableSize = 0

        func readChunk(offset: Int) {
            self.sendCommand(.keyRead, payload: [cat.rawValue, idx, UInt8(offset)]) { response in
                if cat == .api, offset >= 32, response == Data([ImmurokStatus.waitFingerprint.rawValue]) {
                    onExpired?()
                    completion(nil)
                    return
                }
                guard let response = response, response.count > 3,
                      response[0] == ImmurokStatus.ok.rawValue else {
                    completion(nil)
                    return
                }

                // Response: [OK][total_lo:1B][off:1B][data...]
                let deviceTotal = Int(response[1])
                let respOffset = Int(response[2])
                let chunkData = response.subdata(in: 3..<response.count)

                // Use device-reported readable size from first chunk
                if accumulated.isEmpty {
                    readableSize = deviceTotal > 0 ? deviceTotal : cat.entrySize
                    accumulated = Data(count: readableSize)
                }

                let copyLen = min(chunkData.count, readableSize - respOffset)
                guard copyLen > 0 else {
                    completion(nil)
                    return
                }
                accumulated.replaceSubrange(respOffset..<(respOffset + copyLen), with: chunkData.prefix(copyLen))

                let nextOffset = respOffset + copyLen
                if nextOffset >= readableSize {
                    completion(accumulated)
                } else {
                    readChunk(offset: nextOffset)
                }
            }
        }

        readChunk(offset: 0)
    }

    /// Write a complete key entry via chunked writes + commit (with FP gate)
    func writeKeyEntry(owner: DeviceActivityCoordinator.Token, cat: KeystoreCategory, idx: UInt8, data: Data, completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected else {
            completion(false)
            return
        }

        let chunkSize = 59

        func writeChunk(offset: Int) {
            let remaining = data.count - offset
            let len = min(remaining, chunkSize)
            var payload: [UInt8] = [cat.rawValue, idx, UInt8(offset)]
            payload.append(contentsOf: data[offset..<(offset + len)])

            self.sendCommand(.keyWrite, owner: owner, payload: payload) { response in
                guard let response = response, response.count >= 1,
                      response[0] == ImmurokStatus.ok.rawValue else {
                    completion(false)
                    return
                }

                let nextOffset = offset + len
                if nextOffset >= data.count {
                    // All chunks written, send commit
                    self.commitKeyEntry(owner: owner, cat: cat, idx: idx, completion: completion)
                } else {
                    writeChunk(offset: nextOffset)
                }
            }
        }

        writeChunk(offset: 0)
    }

    /// Commit staged key entry (with FP gate handling)
    private func commitKeyEntry(owner: DeviceActivityCoordinator.Token, cat: KeystoreCategory, idx: UInt8, completion: @escaping (Bool) -> Void) {
        sendCommand(.keyCommit, owner: owner, payload: [cat.rawValue, idx]) { [weak self] response in
            guard let response = response, response.count >= 1 else {
                completion(false)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue {
                completion(true)
            } else if status == ImmurokStatus.waitFingerprint.rawValue {
                self?.armGate(owner: owner, command: .keyCommit) { completion($0?.first == 0) }
                BLEManager.notifyGateRequired(owner: owner)
            } else {
                completion(false)
            }
        }
    }

    /// Delete a key entry (with FP gate handling)
    func deleteKeyEntry(owner: DeviceActivityCoordinator.Token, cat: KeystoreCategory, idx: UInt8, completion: @escaping (Bool) -> Void) {
        guard deviceState.isConnected else {
            completion(false)
            return
        }

        sendCommand(.keyDelete, owner: owner, payload: [cat.rawValue, idx]) { [weak self] response in
            guard let response = response, response.count >= 1 else {
                completion(false)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue {
                completion(true)
            } else if status == ImmurokStatus.waitFingerprint.rawValue {
                self?.armGate(owner: owner, command: .keyDelete) { completion($0?.first == 0) }
                BLEManager.notifyGateRequired(owner: owner)
            } else {
                completion(false)
            }
        }
    }

    // MARK: - SSH Crypto Methods

    /// Reverse byte order of a 32-byte coordinate (LE↔BE)
    private func reverseCoordinate(_ data: Data) -> Data {
        Data(data.reversed())
    }

    /// Convert 64-byte signature/pubkey endianness (two 32B coordinates, each reversed)
    func convertEndianness64(_ data: Data) -> Data {
        guard data.count == 64 else { return data }
        return reverseCoordinate(data[data.startIndex..<(data.startIndex + 32)])
             + reverseCoordinate(data[(data.startIndex + 32)..<(data.startIndex + 64)])
    }

    /// Read result buffer from device (chunked, KEY_RESULT command)
    func readResultBuffer(completion: @escaping (Data?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        var accumulated = Data()

        func readChunk(offset: UInt8) {
            self.sendCommand(.keyResult, payload: [offset]) { response in
                // Response: [OK][total:1B][off:1B][data...]
                guard let response = response, response.count > 3,
                      response[0] == ImmurokStatus.ok.rawValue else {
                    completion(nil)
                    return
                }

                let total = Int(response[1])
                let off = Int(response[2])
                let chunkData = response.subdata(in: 3..<response.count)

                if accumulated.count < total {
                    accumulated = Data(count: total)
                }

                let copyLen = min(chunkData.count, total - off)
                guard copyLen > 0 else {
                    completion(nil)
                    return
                }
                accumulated.replaceSubrange(off..<(off + copyLen), with: chunkData.prefix(copyLen))

                let nextOffset = off + copyLen
                if nextOffset >= total {
                    completion(accumulated.prefix(total))
                } else {
                    readChunk(offset: UInt8(nextOffset))
                }
            }
        }

        readChunk(offset: 0)
    }

    /// ECDSA P-256 sign a 32-byte hash using SSH key at idx (FP gated)
    /// Returns 64-byte signature (r||s, big-endian) on success
    func sshSign(owner: DeviceActivityCoordinator.Token, idx: UInt8, hash: Data, completion: @escaping (Data?) -> Void) {
        guard deviceState.isConnected, hash.count == 32 else {
            completion(nil)
            return
        }

        // Payload: [cat=0][idx][hash_off=0][hash_data_32B]
        var payload: [UInt8] = [0x00, idx, 0x00]
        payload.append(contentsOf: hash)

        sendCommand(.keySign, owner: owner, payload: payload, timeout: 15.0) { [weak self] response in
            guard let self = self, let response = response, response.count >= 1 else {
                completion(nil)
                return
            }

            let status = response[0]
            if status == ImmurokStatus.ok.rawValue && response.count >= 2 {
                // Sign completed immediately, read result buffer
                self.readResultBuffer { data in
                    guard let data = data, data.count == 64 else {
                        completion(nil)
                        return
                    }
                    // Convert LE to BE
                    completion(self.convertEndianness64(data))
                }
            } else if status == ImmurokStatus.waitFingerprint.rawValue || status == 0x10 {
                // 0x11 WAIT_FP = need fingerprint, 0x10 = cooldown (approved, signing in progress)
                let needsFP = status == ImmurokStatus.waitFingerprint.rawValue
                self.armGate(owner: owner, command: .keySign, needsTouch: needsFP) { response in
                    guard response?.first == 0 else {
                        completion(nil)
                        return
                    }
                    self.readResultBuffer { data in
                        guard let data = data, data.count == 64 else {
                            completion(nil)
                            return
                        }
                        completion(self.convertEndianness64(data))
                    }
                }
                if needsFP {
                    self.onFingerprintGateRequired?()
                    BLEManager.notifyGateRequired(owner: owner)
                } else {
                    self.onFingerprintGateApproved?()
                }
            } else {
                completion(nil)
            }
        }
    }

    /// Get public key for SSH key at idx (no FP gate)
    /// Returns 64-byte public key (x||y, big-endian)
    func sshGetPublicKey(idx: UInt8, completion: @escaping (Data?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        sendCommand(.keyGetPub, payload: [0x00, idx]) { [weak self] response in
            guard let self = self, let response = response, response.count >= 2,
                  response[0] == ImmurokStatus.ok.rawValue else {
                completion(nil)
                return
            }

            self.readResultBuffer { data in
                guard let data = data, data.count == 64 else {
                    completion(nil)
                    return
                }
                // Convert LE to BE
                completion(self.convertEndianness64(data))
            }
        }
    }

    /// Generate a new P-256 keypair on device (FP gated)
    /// Returns (index, publicKey_64B_BE) on success
    func sshGenerateKey(owner: DeviceActivityCoordinator.Token, name: String, completion: @escaping ((idx: Int, publicKey: Data)?) -> Void) {
        guard deviceState.isConnected else {
            completion(nil)
            return
        }

        // Prepare 16-byte name (zero-padded)
        var nameBytes = [UInt8](repeating: 0, count: 16)
        let nameData = Array(name.utf8.prefix(16))
        for (i, b) in nameData.enumerated() { nameBytes[i] = b }

        var payload: [UInt8] = [0x00]  // cat=SSH
        payload.append(contentsOf: nameBytes)

        sendCommand(.keyGenerate, owner: owner, payload: payload, timeout: 15.0) { [weak self] response in
            guard let self = self, let response = response, response.count >= 1 else {
                completion(nil)
                return
            }

            let status = response[0]

            func readKey(at index: Int) {
                self.readResultBuffer { data in
                    guard let data, data.count == 64 else { completion(nil); return }
                    completion((idx: index, publicKey: self.convertEndianness64(data)))
                }
            }

            func handleResult(_ result: Data?) {
                guard let result, result.first == 0 else { completion(nil); return }
                if result.count >= 3 {
                    readKey(at: Int(result[2]))
                } else {
                    // Older devices may omit the appended index.
                    self.getKeyCount(cat: .ssh) { count in
                        guard count > 0 else { completion(nil); return }
                        readKey(at: count - 1)
                    }
                }
            }

            if status == ImmurokStatus.waitFingerprint.rawValue {
                self.armGate(owner: owner, command: .keyGenerate, reply: handleResult)
                BLEManager.notifyGateRequired(owner: owner)
            } else {
                handleResult(response)
            }
        }
    }

    private static func notifyGateRequired(owner: DeviceActivityCoordinator.Token) {
        DispatchQueue.main.async {
            guard DeviceActivityCoordinator.shared.currentToken == owner else { return }
            NotificationCenter.default.post(name: fingerprintGateRequiredNotification, object: owner)
        }
    }

    private func armGate(owner: DeviceActivityCoordinator.Token, command: ImmurokCommand, needsTouch: Bool = true,
                         reply: @escaping (Data?) -> Void) {
        pendingGate = PendingFingerprintGate(owner: owner, command: command, reply: reply, awaitingTouch: needsTouch)
        fpFailureCount = 0
        gateGeneration &+= 1
        let myGeneration = gateGeneration
        queue.asyncAfter(deadline: .now() + 25) { [weak self] in
            guard let self, self.gateGeneration == myGeneration else { return }
            self.cancelPendingGate()
        }
    }

    // MARK: - Private Methods

    /// Send ACK for fingerprint match notification
    /// Must go through the command queue to avoid response mismatch with in-flight commands.
    private func sendAck() {
        guard deviceState.isConnected else {
            NSLog("BLEManager: Cannot send ACK - not connected")
            return
        }

        sendCommand(.fpMatchAck, timeout: 3.0) { _ in
            NSLog("BLEManager: ACK completed")
        }
    }

    private func sendCommand(_ command: ImmurokCommand, owner: DeviceActivityCoordinator.Token? = nil,
                             payload: [UInt8] = [], timeout: TimeInterval = 5.0, completion: @escaping (Data?) -> Void) {
        if isOnBLEQueue {
            // Called from within a BLE callback chain — execute synchronously
            enqueueOrExecute(command, owner: owner, payload: payload, timeout: timeout, completion: completion)
        } else {
            // Called from external thread — dispatch to BLE queue
            queue.async { [weak self] in
                self?.enqueueOrExecute(command, owner: owner, payload: payload, timeout: timeout, completion: completion)
            }
        }
    }

    /// Enqueue or execute a command (must be called on BLE queue)
    private func enqueueOrExecute(_ command: ImmurokCommand, owner: DeviceActivityCoordinator.Token?,
                                  payload: [UInt8], timeout: TimeInterval, completion: @escaping (Data?) -> Void) {
        guard deviceState.isConnected || command == .challenge else {
            completion(nil)
            return
        }
        if commandInFlight {
            let inFlight = currentCommand
            let depth = commandQueue.count + 1
            Task { @MainActor in
                LogManager.shared.log("queued cmd=0x\(String(format: "%02x", command.rawValue)) behind 0x\(String(format: "%02x", inFlight?.rawValue ?? 0)) (depth \(depth))")
            }
            commandQueue.append((command: command, owner: owner, payload: payload, timeout: timeout, completion: completion))
            return
        }
        executeSend(command, owner: owner, payload: payload, timeout: timeout, completion: completion)
    }

    /// Execute a command immediately (must be called on BLE queue, commandInFlight must be false)
    private func executeSend(_ command: ImmurokCommand, owner: DeviceActivityCoordinator.Token?,
                             payload: [UInt8], timeout: TimeInterval, completion: @escaping (Data?) -> Void) {
        if let owner {
            guard DeviceActivityCoordinator.shared.currentToken == owner,
                  command == .enrollCancel || (owner != cancelledOwner && !isCleaningUpAuthorization && !authBlocked) else {
                completion(nil)
                if !commandInFlight { dequeueNext() }
                return
            }
        }
        guard let cmdChar = cmdCharacteristic, let peripheral = peripheral else {
            completion(nil)
            dequeueNext()
            return
        }

        commandInFlight = true
        currentCommand = command

        // Build packet: [command][length][payload...]
        var data = Data(repeating: 0, count: 2 + payload.count)
        data[0] = command.rawValue
        data[1] = UInt8(payload.count)
        for (i, byte) in payload.enumerated() {
            data[2 + i] = byte
        }

        let hexStr = BLELogRedaction.tx(command: command.rawValue, packet: data)
        Task { @MainActor in LogManager.shared.log("TX cmd=0x\(String(format: "%02x", command.rawValue)) [\(hexStr)]") }

        commandGeneration &+= 1
        let myGeneration = commandGeneration
        responseCallback = { [weak self] response in
            // A missing first reply can mean a lost WAIT_FP. Do not release a
            // destructive operation while the device could still be waiting.
            if response == nil, PendingFingerprintGate.canWait(for: command),
               let self, self.deviceState.isConnected, let owner,
               DeviceActivityCoordinator.shared.currentToken == owner {
                self.pendingGate = PendingFingerprintGate(owner: owner, command: command, reply: completion)
                self.cancelPendingGate()
            } else {
                completion(response)
            }
        }

        // Timeout — only fires if no newer command has been sent since
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self, self.commandGeneration == myGeneration else { return }
            if let cb = self.responseCallback {
                Task { @MainActor in LogManager.shared.log("TX timeout cmd=0x\(String(format: "%02x", command.rawValue))") }
                self.responseCallback = nil
                self.commandInFlight = false
                self.currentCommand = nil
                cb(nil)
                if !self.commandInFlight {
                    self.dequeueNext()
                }
            }
        }

        peripheral.writeValue(data, for: cmdChar, type: .withResponse)
    }

    /// Dequeue and execute the next queued command (must be called on BLE queue)
    private func dequeueNext() {
        guard !commandQueue.isEmpty else { return }
        let next = commandQueue.removeFirst()
        executeSend(next.command, owner: next.owner, payload: next.payload, timeout: next.timeout, completion: next.completion)
    }

    /// Release the commandInFlight hold taken when an FP gate was armed
    /// (KEY_SIGN/KEY_GENERATE/KEY_OTP_GET WAIT_FP) and drain queued
    /// commands. Mirrors the dispatcher's post-callback dance at the bottom
    /// of handleData: chained sendCommand calls inside `body` re-take the
    /// hold via executeSend, otherwise we drain. Must be called on BLE queue.
    private func releaseGateHold(_ body: () -> Void) {
        gateGeneration &+= 1
        commandInFlight = false
        currentCommand = nil
        body()
        if !commandInFlight {
            dequeueNext()
        }
    }

    private func invalidateAuthorization() {
        if authStarting || fingerprintResultCompletion != nil { legacyTouch.record() }
        gateGeneration &+= 1
        cancelledOwner = nil
        authOwner = nil
        readiness.update(.disconnected)
        finishEnrollment()
        firmwareVersion = nil
        isDeviceVerified = false
        ApprovalCooldown.shared.disconnected()
        authCancelled = true
        authStarting = false
        fingerprintTimeoutWorkItem?.cancel()
        let failed = fingerprintResultCompletion
        fingerprintResultCompletion = nil
        failed?(.unavailable)
        let gate = pendingGate
        pendingGate = nil
        gate?.reply(nil)
        setCleanup(.idle)
        authBlocked = false
    }

    private func scheduleReconnect(after delay: TimeInterval) {
        stopReconnectTimer()
        guard !displaySleeping, centralManager.state == .poweredOn else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in self?.doConnect() }
        reconnectTimer = timer
        timer.resume()
    }

    private func stopReconnectTimer() {
        reconnectTimer?.cancel()
        reconnectTimer = nil
    }


    // MARK: - OTA Methods

    /// Write data to OTA characteristic, then poll-read response
    /// Firmware may return empty data if async operation (e.g. ERASE) is still in progress.
    /// We retry reads every pollInterval until non-empty data arrives or timeout.
    func otaWriteAndRead(data: Data, timeout: TimeInterval = 5.0, pollInterval: TimeInterval = 0.2, completion: @escaping (Data?) -> Void) {
        queue.async { self.otaQuietUntil = .now() + 15 }
        guard let otaChar = otaCharacteristic, let peripheral = peripheral else {
            NSLog("BLEManager: OTA characteristic not available")
            completion(nil)
            return
        }

        var completed = false
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard !completed else { return }
            completed = true
            NSLog("BLEManager: OTA read timeout after %.1fs", timeout)
            self?.otaReadCallback = nil
            completion(nil)
        }
        queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

        // Read callback that retries on empty data
        func setupReadCallback() {
            self.otaReadCallback = { [weak self] readData in
                guard !completed else { return }
                if let d = readData, d.count > 0 {
                    completed = true
                    timeoutItem.cancel()
                    completion(d)
                } else {
                    // Empty response — async operation still in progress, retry
                    self?.queue.asyncAfter(deadline: .now() + pollInterval) {
                        guard !completed else { return }
                        setupReadCallback()
                        peripheral.readValue(for: otaChar)
                    }
                }
            }
        }

        setupReadCallback()
        peripheral.writeValue(data, for: otaChar, type: .withResponse)
    }

    /// Write data to OTA characteristic using Write Without Response.
    /// Faster than Write With Response — no BLE round-trip per packet.
    /// Requires firmware to have requested latency 0 during OTA.
    /// Data integrity verified by SHA256+HMAC at OTA END.
    func otaWriteOnly(data: Data, completion: @escaping (Bool) -> Void) {
        queue.async { self.otaQuietUntil = .now() + 15 }
        guard let otaChar = otaCharacteristic, let peripheral = peripheral else {
            completion(false)
            return
        }

        peripheral.writeValue(data, for: otaChar, type: .withoutResponse)

        if peripheral.canSendWriteWithoutResponse {
            completion(true)
        } else {
            otaWriteReadyCallback = completion
        }
    }

    /// Check if OTA service is available
    var isOTAAvailable: Bool {
        return otaCharacteristic != nil && deviceState.isConnected
    }

    func stop() {
        queue.async {
            self.displaySleeping = true
            self.stopReconnectTimer()
            self.disconnect()
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        NSLog("BLEManager: Central state: %d", central.state.rawValue)

        let oldStatus = bluetoothAuthStatus

        switch central.state {
        case .poweredOn:
            bluetoothAuthStatus = .authorized
            if deviceState.isConnected {
                NSLog("BLEManager: Already connected, skip reconnect")
            } else if displaySleeping {
                NSLog("BLEManager: Screen locked, defer reconnect until unlock")
            } else {
                restartSearch()
            }

        case .unauthorized:
            bluetoothAuthStatus = .denied
            NSLog("BLEManager: Bluetooth permission denied")

        case .poweredOff, .resetting:
            bluetoothAuthStatus = central.state == .poweredOff ? .poweredOff : .notDetermined
            NSLog("BLEManager: Bluetooth unavailable")
            // Bluetooth off implicitly disconnects all peripherals,
            // but didDisconnectPeripheral may not be called
            if deviceState != .disconnected {
                deviceState = .disconnected
                isDeviceVerified = false
                peripheral?.delegate = nil
                peripheral = nil
                connectingStartTime = nil
                verifyingCandidate = false
                cmdCharacteristic = nil
                rspCharacteristic = nil
                otaCharacteristic = nil
                responseCallback?(nil)
                responseCallback = nil
                commandInFlight = false
                currentCommand = nil
                let pending = commandQueue
                commandQueue.removeAll()
                for item in pending { item.completion(nil) }
                invalidateAuthorization()
                onDeviceDisconnected?()
            }
            stopReconnectTimer()

        case .unsupported:
            bluetoothAuthStatus = .unsupported
            NSLog("BLEManager: Bluetooth is not supported")

        case .unknown:
            bluetoothAuthStatus = .notDetermined
            NSLog("BLEManager: Bluetooth state unknown")

        @unknown default:
            bluetoothAuthStatus = .notDetermined
        }

        // Notify if status changed
        if oldStatus != bluetoothAuthStatus {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onBluetoothStatusChanged?(self.bluetoothAuthStatus)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral, deviceState == .connecting else { return }
        NSLog("BLEManager: Connected to %@", peripheral.name ?? "unknown")
        Task { @MainActor in LogManager.shared.log("BLE connected: \(peripheral.name ?? "unknown")") }
        peripheral.discoverServices([IMMUROK_SERVICE_UUID, OTA_SERVICE_UUID, DEVICE_INFO_SERVICE_UUID, BATTERY_SERVICE_UUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if deviceState == .connecting {
            discardCandidate(peripheral)
            return
        }
        peripheral.delegate = nil
        self.peripheral = nil
        deviceState = .disconnected
        cmdCharacteristic = nil
        rspCharacteristic = nil
        let reason = error?.localizedDescription ?? "clean"
        testEventTap?(.disconnected(reason))
        NSLog("BLEManager: Disconnected (displaySleeping=%d, reason=%@)", displaySleeping, reason)
        Task { @MainActor in LogManager.shared.log("BLE disconnected: \(reason)") }

        responseCallback?(nil)
        responseCallback = nil
        commandInFlight = false
        currentCommand = nil
        otaReadCallback?(nil)
        otaReadCallback = nil
        // OTA PROM 分块写走 write-without-response 背压：otaWriteOnly 在缓冲区满时把
        // completion 存进 otaWriteReadyCallback，只等 peripheralIsReady(toSend...)
        // 回调。断链后这个回调永远不会再来——必须在这里主动以 false 唤醒，否则
        // BLEManager+OTATransport.writeNoResponse 的 continuation 永久挂起，
        // OTAEngine.push 卡死，调用方（TestHooks handleOta）的 600s 阻塞等待
        // 也跟着永久占用 DeviceActivityCoordinator 的 .auth 令牌。
        otaWriteReadyCallback?(false)
        // 设备断连即退出诊断模式；调试页的续期定时器会在重连后重新打开。
        fpDiagActive = false
        otaWriteReadyCallback = nil
        // 断链后 didReadRSSI 不会再来，把在等的回调以 nil 收尾
        let pendingRSSI = rssiCompletions
        rssiCompletions.removeAll()
        for cb in pendingRSSI { cb(nil) }
        otaCharacteristic = nil
        invalidateAuthorization()

        // Flush command queue
        let pending = commandQueue
        commandQueue.removeAll()
        for item in pending { item.completion(nil) }

        // Cancel pending pair-button wait
        if let cb = pendingPairButton {
            pendingPairButton = nil
            cb(.failure(.generic))
        }

        onDeviceDisconnected?()

        searchLoggedThisEpisode = false
        if !displaySleeping {
            scheduleReconnect(after: 1)
        } else {
            // Don't reconnect during sleep — active BLE reconnection can wake macOS.
            // Reconnection is deferred to onScreenDidWake.
            NSLog("BLEManager: Screen locked, defer reconnect until wake")
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        NSLog("BLEManager: Failed to connect: %@", error?.localizedDescription ?? "unknown")
        discardCandidate(peripheral)
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral === self.peripheral else { return }
        // 127 是 HCI 的「RSSI 不可用」
        let value: Int? = (error == nil && RSSI.intValue != 127) ? RSSI.intValue : nil
        let pending = rssiCompletions
        rssiCompletions.removeAll()
        for cb in pending { cb(value) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral, deviceState == .connecting, !verifyingCandidate else { return }
        guard error == nil,
              let service = peripheral.services?.first(where: { $0.uuid == IMMUROK_SERVICE_UUID }) else {
            discardCandidate(peripheral)
            return
        }
        peripheral.discoverCharacteristics([IMMUROK_CMD_CHAR_UUID, IMMUROK_RSP_CHAR_UUID], for: service)
    }

    private func verifyCandidate(_ device: CBPeripheral) {
        stopReconnectTimer()
        connectingStartTime = nil
        verifyingCandidate = true
        let security = ImmurokSecurity.shared
        guard security.isPaired else {
            acceptCandidate(device, verified: false)
            return
        }

        // Preserve the fast path for a previously verified system bond.
        if security.verifiedDeviceID == device.identifier {
            Task { @MainActor in LogManager.shared.log("Device verified (cached)") }
            acceptCandidate(device, verified: true)
            return
        }

        let nonce = security.generateChallenge()
        let connection = rspCharacteristic
        sendCommand(.challenge, payload: Array(nonce)) { [weak self] response in
            guard let self, self.verifyingCandidate, self.peripheral === device,
                  self.rspCharacteristic === connection else { return }
            let decision = DeviceReconnectPolicy.decision(
                response: response,
                soleCandidate: self.centralManager.retrieveConnectedPeripherals(
                    withServices: [IMMUROK_SERVICE_UUID]).map { $0.identifier } == [device.identifier]
            ) { security.verifyChallengeResponse(nonce: nonce, response: $0) }
            switch decision {
            case .verified:
                security.saveVerifiedDevice(uuid: device.identifier.uuidString)
                Task { @MainActor in LogManager.shared.log("Device verified") }
                self.acceptCandidate(device, verified: true)
            case .setup:
                self.acceptCandidate(device, verified: false)
            case .reject, .retry:
                Task { @MainActor in
                    LogManager.shared.log(decision == .reject ? "BLE: candidate rejected" : "BLE: verification unavailable")
                }
                self.discardCandidate(device, identityMismatch: decision == .reject)
            }
        }
    }

    private func acceptCandidate(_ device: CBPeripheral, verified: Bool) {
        verifyingCandidate = false
        reconnectPolicy.restart()
        let name = DeviceReconnectPolicy.displayName(device.name)
        readiness.update(.connected)
        deviceState = .connected(name: name)
        if verified {
            verifiedConnection()
        } else {
            // First binding or a reset device. Only explicit pairing can
            // replace an existing local key.
            isDeviceVerified = false
            readiness.update(.blocked)
        }
        for service in device.services ?? [] {
            switch service.uuid {
            case OTA_SERVICE_UUID: device.discoverCharacteristics([OTA_CHAR_UUID], for: service)
            case DEVICE_INFO_SERVICE_UUID: device.discoverCharacteristics([FIRMWARE_REV_CHAR_UUID], for: service)
            case BATTERY_SERVICE_UUID: device.discoverCharacteristics([BATTERY_LEVEL_CHAR_UUID], for: service)
            default: break
            }
        }
        Task { @MainActor in LogManager.shared.log("GATT ready: \(name)") }
        testEventTap?(.connected(name))
        onDeviceConnected?(name)
    }

    func peripheralDidUpdateName(_ peripheral: CBPeripheral) {
        guard peripheral === self.peripheral, case .connected(let previous) = deviceState else { return }
        let name = DeviceReconnectPolicy.displayName(peripheral.name)
        guard name != previous else { return }
        deviceState = .connected(name: name)
        onDeviceNameChanged?(name)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if service.uuid == IMMUROK_SERVICE_UUID {
            guard deviceState == .connecting, !verifyingCandidate else { return }
        } else if !deviceState.isConnected { return }
        guard error == nil, let characteristics = service.characteristics else {
            if service.uuid == IMMUROK_SERVICE_UUID { discardCandidate(peripheral) }
            return
        }

        for char in characteristics {
            if char.uuid == IMMUROK_CMD_CHAR_UUID {
                cmdCharacteristic = char
                NSLog("BLEManager: Found CMD characteristic")
            } else if char.uuid == IMMUROK_RSP_CHAR_UUID {
                rspCharacteristic = char
                NSLog("BLEManager: Found RSP characteristic")
            } else if char.uuid == OTA_CHAR_UUID {
                otaCharacteristic = char
                NSLog("BLEManager: Found OTA characteristic")
            } else if char.uuid == FIRMWARE_REV_CHAR_UUID {
                NSLog("BLEManager: Found Firmware Revision characteristic, reading...")
                peripheral.readValue(for: char)
            } else if char.uuid == BATTERY_LEVEL_CHAR_UUID {
                // TEMP 2026-05-16: BAS push 验证测试
                // 显式 setNotifyValue(false) — 必须主动写 CCCD = 0x0000 才真正退订，
                // 因为旧版 app 订阅过的 CCCD 会被 GAPBondMgr 持久化到设备 EEPROM,
                // 下次重连设备自动恢复 CCCD=1 继续发 notify (不写 false 就还在订阅).
                // 仍然做 one-shot read 取连接时初值.
                NSLog("BLEManager: Found Battery Level char — ONE-SHOT READ + EXPLICIT UNSUBSCRIBE (test)")
                peripheral.readValue(for: char)
                if char.properties.contains(.notify) {
                    peripheral.setNotifyValue(false, for: char)  // ← 主动退订
                }
            }
        }

        guard service.uuid == IMMUROK_SERVICE_UUID else { return }
        guard cmdCharacteristic != nil, let rsp = rspCharacteristic, rsp.properties.contains(.notify) else {
            discardCandidate(peripheral)
            return
        }
        peripheral.setNotifyValue(true, for: rsp)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, characteristic === rspCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            NSLog("BLEManager: Response notifications unavailable; reconnecting")
            if deviceState.isConnected { centralManager.cancelPeripheralConnection(peripheral) }
            else { discardCandidate(peripheral) }
            return
        }
        guard deviceState == .connecting, !verifyingCandidate else { return }
        verifyCandidate(peripheral)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        let cb = otaWriteReadyCallback
        otaWriteReadyCallback = nil
        cb?(true)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if characteristic.uuid == OTA_CHAR_UUID {
            // otaWriteOnly: write-only mode (no read), signal completion immediately
            if let cb = otaWriteReadyCallback {
                otaWriteReadyCallback = nil
                if let error = error {
                    NSLog("BLEManager: OTA write error: %@", error.localizedDescription)
                    cb(false)
                } else {
                    cb(true)
                }
                return
            }

            // otaWriteAndRead: write-then-read mode (for INFO, ERASE, HEADER, END)
            if let error = error {
                NSLog("BLEManager: OTA write error: %@", error.localizedDescription)
                let cb = otaReadCallback
                otaReadCallback = nil
                cb?(nil)
            } else {
                queue.asyncAfter(deadline: .now() + 0.05) {
                    peripheral.readValue(for: characteristic)
                }
            }
            return
        }

        guard characteristic === cmdCharacteristic else { return }
        if let error = error {
            NSLog("BLEManager: Write error: %@", error.localizedDescription)
            if let cb = responseCallback {
                responseCallback = nil
                commandInFlight = false
                currentCommand = nil
                cb(nil)
                if !commandInFlight { dequeueNext() }
            }
        }
        // Don't call readValue - device sends response via notification
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        // Handle Firmware Revision read
        if characteristic.uuid == FIRMWARE_REV_CHAR_UUID {
            if let data = characteristic.value, let version = String(data: data, encoding: .utf8) {
                NSLog("BLEManager: Firmware version: %@", version)
                DispatchQueue.main.async { [weak self] in
                    self?.onFirmwareVersionRead?(version)
                }
            }
            return
        }

        // Handle Battery Level read + notify (standard BAS 0x2A19, 1 byte 0-100)
        if characteristic.uuid == BATTERY_LEVEL_CHAR_UUID {
            if let data = characteristic.value, let pct = data.first {
                NSLog("BLEManager: Battery Level push: %d%%", pct)
                DispatchQueue.main.async { [weak self] in
                    self?.onBatteryLevelNotified?(Int(pct))
                }
            }
            return
        }


        // Handle OTA characteristic reads separately
        if characteristic.uuid == OTA_CHAR_UUID {
            let cb = otaReadCallback
            otaReadCallback = nil
            if let error = error {
                NSLog("BLEManager: OTA read error: %@", error.localizedDescription)
                cb?(nil)
            } else {
                cb?(characteristic.value)
            }
            return
        }

        guard characteristic === rspCharacteristic else { return }
        if !deviceState.isConnected {
            // Before selection only the challenge can own a response.
            guard verifyingCandidate, currentCommand == .challenge else { return }
            if let data = characteristic.value, error == nil, !data.isEmpty,
               data.first != ImmurokCommand.challenge.rawValue, data != Data([0xFD]) { return }
        }
        testEventTap?(.rx(characteristic.value ?? Data()))
        guard error == nil, let data = characteristic.value, data.count >= 1 else {
            NSLog("BLEManager: didUpdateValueFor - empty data")
            if let cb = responseCallback {
                responseCallback = nil
                commandInFlight = false
                currentCommand = nil
                cb(nil)
                if !commandInFlight { dequeueNext() }
            }
            return
        }

        // Revoke has a distinct two-byte ACK. Earlier responses cannot
        // fulfill the next request, even when a previous touch arrives late.
        if responseCallback != nil, currentCommand == .authRevoke || currentCommand == .gateCancel,
           !Revocation.accepts(data, modern: currentCommand == .authRevoke) { return }
        let rxHex = BLELogRedaction.rx(data, inFlight: responseCallback != nil ? currentCommand?.rawValue : nil,
                                       gateDataPending: pendingGate?.command == .keyOTPGet)
        NSLog("BLEManager: didUpdateValueFor - data[%d]: %@, hasCallback=%d",
              data.count, rxHex, responseCallback != nil ? 1 : 0)
        Task { @MainActor in LogManager.shared.log("RX [\(rxHex)] (\(data.count)B)") }

        // Connection parameter update notification from firmware: [0xF0, interval_hi, interval_lo, latency, timeout_hi, timeout_lo]
        if data[0] == 0xF0 && data.count == 6 {
            let interval = (UInt16(data[1]) << 8) | UInt16(data[2])
            let latency = data[3]
            let timeout = (UInt16(data[4]) << 8) | UInt16(data[5])
            let intervalMs = String(format: "%.1f", Double(interval) * 1.25)
            let timeoutMs = timeout * 10
            NSLog("BLEManager: Param update: interval=%@ms, latency=%d, timeout=%dms", intervalMs, latency, timeoutMs)
            Task { @MainActor in LogManager.shared.log("BLE params updated: interval=\(intervalMs)ms latency=\(latency) timeout=\(timeoutMs)ms") }
            return
        }

        // PAIR button event notification: [0x34, status]
        //   0x00 = 30s timeout, 0x01 = pressed (ECDH starting), 0x02 = cancelled,
        //   0x03 = 指纹已通过，改等按键（仅登记第二台主机时出现）
        if data[0] == ImmurokCommand.pairButton.rawValue && data.count == 2 {
            let status = data[1]
            NSLog("BLEManager: Pair button event: 0x%02x", status)
            switch status {
            case 0x03:
                DispatchQueue.main.async { [weak self] in
                    self?.onPairFingerprintConfirmed?()
                }
            case 0x01:
                DispatchQueue.main.async { [weak self] in
                    self?.onPairButtonConfirmed?()
                }
            case 0x00:
                if let cb = self.pendingPairButton {
                    self.pendingPairButton = nil
                    cb(.failure(.buttonTimeout))
                }
            case 0x02:
                if let cb = self.pendingPairButton {
                    self.pendingPairButton = nil
                    cb(.failure(.buttonCancelled))
                }
            default:
                break
            }
            return
        }

        // Delayed PAIR_INIT result while waiting for the device button:
        // device sends [0x30][33B pubkey] only after the user presses the button.
        if data[0] == ImmurokCommand.pairInit.rawValue && data.count >= 34,
           let cb = self.pendingPairButton {
            self.pendingPairButton = nil
            cb(.success(data.subdata(in: 1..<34)))
            return
        }

        // Device refused to run ECDH: BLE connection params inadequate.
        // The device only starts ECDH after the button press, so this arrives
        // during the button wait rather than as the PAIR_INIT response. Left
        // unhandled it would fall through to the 45s outer timeout and be
        // reported as .buttonTimeout — telling users to press a button they
        // already pressed. Route it to the real reason instead.
        if data[0] == 0xE1 && data.count == 1, let cb = self.pendingPairButton {
            NSLog("BLEManager: ECDH rejected by device (0xE1, link params)")
            self.pendingPairButton = nil
            cb(.failure(.linkParams))
            return
        }

        // 固件 1.9.0 起，同一种拒绝改回 [PAIR_INIT][0xFF]（long_op_reject），不再是
        // 裸 0xE1。它在等按键阶段是通知，不是 PAIR_INIT 的应答：长度不够 34，上面
        // 的公钥分支不认，原来一路漏到 45s 外层超时，报成「没有按下按钮」，自动
        // 重试也没走到。make_key 本身失败时固件回的也是这两个字节，分不开；链路
        // 拒绝是实际会遇到的那一种，按它处理，重试对两者都合理。
        // WAIT_BUTTON 是直接应答，正常不会到这里；重发时可能到，排除掉。
        if data[0] == ImmurokCommand.pairInit.rawValue && data.count == 2,
           data[1] != ImmurokStatus.errWaitButton.rawValue,
           let cb = self.pendingPairButton {
            let code = data[1]
            NSLog("BLEManager: PAIR_INIT aborted by device during button wait: 0x%02x", code)
            Task { @MainActor in
                LogManager.shared.log("Pairing aborted by device after button press (0x\(String(format: "%02x", code)))")
            }
            self.pendingPairButton = nil
            cb(.failure(code == ImmurokStatus.errUnknown.rawValue ? .linkParams : .generic))
            return
        }

        // Long-press lock-screen request from device (no payload, single byte).
        // Independent of any preceding 0x21 — AppDelegate decides whether to
        // ignore (screen already locked) or execute (screen unlocked).
        // 指纹诊断上报。只在调试页开着时认，免得和别的应答撞格式。
        if fpDiagActive, let event = FingerprintDiagEvent(data) {
            legacyTouch.record()
            Task { @MainActor in
                LogManager.shared.log("FP diag: outcome=\(event.outcome.rawValue) ack=0x\(String(format: "%02x", event.ack)) "
                                      + "slot=\(event.slot) score=\(event.score) ms=\(event.elapsedMs)")
            }
            DispatchQueue.main.async { [weak self] in
                self?.onFingerprintDiag?(event)
            }
            return
        }

        if data[0] == 0x23 && data.count == 1 {
            legacyTouch.record()
            if fpDiagActive {
                Task { @MainActor in LogManager.shared.log("FP diag: long press (lock suppressed)") }
                DispatchQueue.main.async { [weak self] in
                    self?.onDiagLongPress?()
                }
                return
            }
            NSLog("BLEManager: Lock request (long-press) received")
            Task { @MainActor in LogManager.shared.log("Lock request received (long press)") }
            DispatchQueue.main.async { [weak self] in
                self?.onLockRequest?()
            }
            return
        }

        // Check for signed fingerprint match notification (0x21)
        // Format: [0x21][page_id:2B LE][hmac:8B] = 11 bytes
        if data[0] == 0x21 && data.count == 11 {
            let (pageId, valid) = ImmurokSecurity.shared.verifyFingerprintMatch(data: data)

            if valid {
                legacyTouch.record()
                if authStarting || fingerprintResultCompletion != nil || isCleaningUpAuthorization ||
                    DeviceActivityCoordinator.shared.currentActivity != nil {
                    sendAck()
                    return
                }
                NSLog("BLEManager: FP match verified - page_id=%d", pageId)
                Task { @MainActor in LogManager.shared.log("FP match verified OK id=\(pageId)") }

                // Send ACK
                self.sendAck()

                DispatchQueue.main.async { [weak self] in
                    self?.onFingerprintMatch?(pageId)
                }
            } else {
                NSLog("BLEManager: FP match HMAC verification FAILED")
                Task { @MainActor in LogManager.shared.log("FP match verify failed!") }
            }
            return
        }

        // Check for fingerprint gate result with data (OTP_GET returns [OK][6B code])
        if let gate = pendingGate, gate.command == .keyOTPGet, responseCallback == nil {
            if data[0] == 0x11 && data.count == 4 {
                // Fall through to enrollment status handler below
            } else if data.count == 1 && data[0] == ImmurokStatus.errFpNotMatch.rawValue {
                // Wrong finger. The device keeps the data gate OPEN and only
                // ends it (SEC_ERR_TIMEOUT 0x06) on the final failure / its own
                // timeout. Report the attempt and keep waiting — do NOT resolve
                // the completion here. (The old code's else-branch treated this
                // first 0x07 as terminal, dismissing the UI on attempt 1 while
                // the device kept blinking for attempts 2 and 3.)
                fpFailureCount += 1
                let remaining = 3 - fpFailureCount
                NSLog("BLEManager: FP gate(data): wrong finger (%d/3, %d left)", fpFailureCount, remaining)
                onFingerprintAttemptFailed?(remaining)
                return
            } else {
                // 0x00 (+data) = success; 0x06 / anything else = terminal failure.
                let success = data[0] == ImmurokStatus.ok.rawValue
                NSLog("BLEManager: FP gate data result: 0x%02x (%@)", data[0], success ? "OK" : "failed")
                pendingGate = nil
                releaseGateHold { gate.resolve(success ? data : nil, current: DeviceActivityCoordinator.shared.currentToken) }
                return
            }
        }

        // Check for fingerprint gate result (after WAIT_FP for delete/enroll/setPassword)
        // Device executes cached command after FP match and sends result notification
        if let gate = pendingGate, gate.command != .keyOTPGet, responseCallback == nil {
            // Enrollment status (0x11, 4 bytes) should fall through to enrollment handler
            if data[0] == 0x11 && data.count == 4 {
                // Fall through to enrollment status handler below
            } else if data[0] == 0x10 {
                // FP approved, operation in progress — reset gate timeout for ECDSA
                if gate.awaitingTouch {
                    legacyTouch.record()
                    pendingGate?.awaitingTouch = false
                }
                NSLog("BLEManager: FP gate: fingerprint approved, resetting timeout for operation")
                // Cancel old gate timeout and start a 15s operation timeout
                // (ECDSA ~2s + param update wait up to 10s + margin)
                gateGeneration &+= 1
                let myGen = gateGeneration
                queue.asyncAfter(deadline: .now() + 15.0) { [weak self] in
                    guard let self = self, self.gateGeneration == myGen else { return }
                    if let gate = self.pendingGate {
                        NSLog("BLEManager: FP gate operation timeout (post-approve)")
                        self.pendingGate = nil
                        self.releaseGateHold { gate.reply(nil) }
                    }
                }
                onFingerprintGateApproved?()
                return
            } else if data[0] == ImmurokStatus.errFpNotMatch.rawValue {
                fpFailureCount += 1
                let remaining = 3 - fpFailureCount
                NSLog("BLEManager: FP gate: wrong finger (%d/3, %d left)", fpFailureCount, remaining)
                onFingerprintAttemptFailed?(remaining)
                if fpFailureCount >= 3 {
                    NSLog("BLEManager: FP gate: max failures reached, denying")
                    pendingGate = nil
                    releaseGateHold { gate.reply(nil) }
                }
                return
            } else {
                let success = data[0] == ImmurokStatus.ok.rawValue
                NSLog("BLEManager: FP gate result: 0x%02x (%@)", data[0], success ? "OK" : "failed")
                if data[0] == 0xE1 {
                    // 设备长 ECC 门在 5s 内没谈到足够的 supervision timeout,拒绝签名
                    // (多见于刚重连时 macOS 压低 timeout 的 override 窗口)。SSH agent
                    // 协议只能回失败码,ssh 客户端固定显示 "agent refused operation",
                    // 无法追加文字;这里补记可诊断的原因与重试建议到 immurok.log。
                    Task { @MainActor in
                        LogManager.shared.log("签名被拒：BLE 链路参数不足(设备 0xE1)——多为刚重连时 macOS 压低了 supervision timeout。约 30 秒后重试即可 (agent refused operation, please try again ~30s later)")
                    }
                }
                pendingGate = nil
                releaseGateHold { gate.resolve(success ? data : nil, current: DeviceActivityCoordinator.shared.currentToken) }
                return
            }
        }

        // Check for AUTH_OK notification (fingerprint matched for AUTH_REQUEST)
        // Format: [0x00] = 1 byte OK
        if data.count == 1 && data[0] == ImmurokStatus.ok.rawValue && responseCallback == nil {
            NSLog("BLEManager: Received AUTH_OK notification")
            Task { @MainActor in LogManager.shared.log("AUTH passed") }
            finishAuth(.approved)
            return
        }

        // Check for AUTH_FAILED notification (fingerprint not matched)
        // Format: [0x07] = 1 byte FP_NOT_MATCH — device keeps waiting, don't end operation
        if data.count == 1 && data[0] == ImmurokStatus.errFpNotMatch.rawValue && responseCallback == nil {
            fpFailureCount += 1
            let remaining = 3 - fpFailureCount
            NSLog("BLEManager: Wrong finger during AUTH (%d/3, %d left)", fpFailureCount, remaining)
            onFingerprintAttemptFailed?(remaining)
            if fpFailureCount >= 3 {
                NSLog("BLEManager: AUTH: max failures reached, denying")
                finishAuth(.denied)
            }
            return
        }

        // Terminal AUTH failure. After the first two wrong fingers (0x07 above)
        // the device ends the gate on the third failure — or on its own 25s gate
        // timeout — by sending SEC_ERR_TIMEOUT (0x06) and powering the sensor
        // off. Resolve the local wait now instead of hanging until our 30s
        // timeout (the bug: the UI kept counting down while the device had
        // already stopped blinking).
        if data.count == 1 && data[0] == ImmurokStatus.errTimeout.rawValue
            && responseCallback == nil && fingerprintResultCompletion != nil {
            finishAuth(fpFailureCount >= 2 ? .denied : .timedOut)
            return
        }

        // Check for enrollment status notification (0x11)
        // Format: [0x11, status, current, total] = exactly 4 bytes
        // Note: UNLOCK response is [0x11, nonce...] = 9 bytes, so use exact length check
        if data[0] == 0x11 && data.count == 4 {
            let status = data[1]
            let current = Int(data[2])
            let total = Int(data[3])
            if status != 0 { legacyTouch.record() }
            NSLog("BLEManager: Enrollment status: %d, progress: %d/%d", status, current, total)

            // If a pending responseCallback IS waiting for ENROLL_START's
            // ACK, complete it with success — device's first status frame
            // doubles as that ack. ONLY hijack the callback when the
            // in-flight command really is .enrollStart; firmware now also
            // emits [0x11, WAITING, capture, total] as an enrollment-window
            // keep-alive every ~3s, and the user can issue an unrelated
            // command (GET_STATUS, FP_LIST, battery refresh) during enroll —
            // those callbacks would otherwise be completed with bogus
            // OK-shaped data and report fake success.
            if let cb = responseCallback, currentCommand == .enrollStart {
                NSLog("BLEManager: Completing pending ENROLL_START callback (first enroll status)")
                responseCallback = nil
                commandInFlight = false
                currentCommand = nil
                cb(Data([0x00]))  // Return OK status
                if !commandInFlight { dequeueNext() }
            }

            let event: EnrollEvent
            switch status {
            case 0x00: event = .waiting
            case 0x01: event = .captured
            case 0x02: event = .processing
            case 0x03: event = .liftFinger
            case 0x04: event = .complete
            case 0x06: event = .overlap
            case 0x07: event = .imageSmall
            case 0x08: event = .imageMessy
            case 0xFD, 0xFE, 0xFF: event = .failed
            default:
                if current == total && total > 0 {
                    event = .complete
                } else {
                    event = .waiting
                }
            }

            // 失败帧的 current 字节是原因码（固件 1.8.9+），只有 0xFF 帧带。
            if (event == .complete || event == .failed),
               currentCommand != .enrollCancel, currentCommand != .gateCancel {
                finishEnrollment()
            }
            let reported = event == .failed
                ? EnrollFailReason.fromFrame(status: status, byte2: current) : current

            DispatchQueue.main.async { [weak self] in
                self?.onEnrollStatus?(event, reported, total)
                BLEManager.broadcastEnrollStatus(event, current: reported, total: total)
            }
            return
        }

        // Normal response handling
        // Important: clear callback and in-flight flag BEFORE calling it,
        // so chained callbacks can sendCommand synchronously
        if let callback = responseCallback {
            NSLog("BLEManager: Calling responseCallback with data")
            responseCallback = nil
            commandInFlight = false
            currentCommand = nil
            callback(data)
            // A client can leave before WAIT_FP arrives. Cancel the newly
            // armed gate before draining any queued traffic.
            if let gate = pendingGate,
               gate.owner == cancelledOwner || gate.owner != DeviceActivityCoordinator.shared.currentToken {
                cancelPendingGate()
                return
            }
            // If the callback armed an FP gate (KEY_SIGN/KEY_GENERATE/
            // KEY_OTP_GET/AUTH_REQUEST got WAIT_FP back), keep the queue
            // held until the gate completes — otherwise a queued command
            // (e.g. battery refresh GET_STATUS) executes during the gate
            // window, sets a new responseCallback, and the device's
            // gate/auth notifications (0x10 approve / 0x07 wrong-finger /
            // OK-result) get misrouted to that command's callback.
            // Released by releaseGateHold() at gate-completion sites and by
            // finishAuth() at AUTH_OK/FAIL/timeout sites.
            if pendingGate != nil || fingerprintResultCompletion != nil {
                commandInFlight = true
            }
            // If callback chained a new command, commandInFlight is already true again.
            // Otherwise, dequeue next waiting command.
            if !commandInFlight {
                dequeueNext()
            }
        } else {
            NSLog("BLEManager: No responseCallback for data")
        }
    }
}
