import Combine
import CoreBluetooth
import Foundation
import UIKit
import CryptoKit

/// Shared wire format with firmware/secure_link.h. The handshake is bound to
/// both peers' fresh random challenges. Counters are directional, never reused.
struct BoardChannel {
    private let key: SymmetricKey
    private var sent: UInt32 = 0
    private var received: UInt32 = 0

    init(secret: Data, phone: Data, board: Data) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret),
                                    salt: phone + board, info: Data("joyride-board-v1".utf8),
                                    outputByteCount: 32)
    }

    private func nonce(_ direction: UInt8, counter: Data) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data([direction,0,0,0,0,0,0,0]) + counter)
    }

    mutating func seal(_ data: Data) -> Data? {
        guard sent < .max, !data.isEmpty, data.count <= 492 else { return nil }
        sent += 1
        let count = withUnsafeBytes(of: sent.bigEndian) { Data($0) }
        guard let box = try? AES.GCM.seal(data, using: key, nonce: nonce(1, counter: count)) else { return nil }
        return count + box.ciphertext + box.tag
    }

    mutating func open(_ data: Data) -> Data? {
        guard data.count > 20, data.count <= 512 else { return nil }
        let counter = data.prefix(4)
        let sequence = counter.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard sequence > received,
              let box = try? AES.GCM.SealedBox(nonce: nonce(2, counter: counter),
                                               ciphertext: data.dropFirst(4).dropLast(16),
                                               tag: data.suffix(16)),
              let message = try? AES.GCM.open(box, using: key) else { return nil }
        received = sequence
        return message
    }
}

private enum BoardEnrollment {
    static let account = "joyride.board.v1"
    static let identifier = "joyride.board.peripheral.v1"

    static func load() -> Data? {
        let file = URL.cachesDirectory.appendingPathComponent("joyride-enrollment.bin")
        if let bytes = try? Data(contentsOf: file) {
            guard bytes.count == 32, Keychain.set(bytes.base64EncodedString(), account: account) else { return nil }
            UserDefaults.standard.removeObject(forKey: identifier)
            do { try FileManager.default.removeItem(at: file) } catch { return nil }
        }
        guard let encoded = Keychain.get(account), let bytes = Data(base64Encoded: encoded),
              bytes.count == 32 else { return nil }
        return bytes
    }
}

enum HandsPacket {
    static func encode(_ packet: [String: Any], limit: Int)
        -> (data: Data, id: UInt32, packet: [String: Any])? {
        var packet = packet
        let id = (packet["id"] as? NSNumber)?.uint32Value ?? UInt32.random(in: 1...UInt32.max)
        guard id != 0 else { return nil }
        packet["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: packet),
              data.count <= limit else { return nil }
        return (data, id, packet)
    }
}

/// An iOS keyboard connection can outlive the app's own control channel.
enum BoardRecovery: Equatable {
    case wait, discover, restart

    static func action(scanning: Bool, powered: Bool, unlocked: Bool,
                       ready: Bool, attached: Bool) -> Self {
        guard scanning, powered, unlocked, !ready else { return .wait }
        return attached ? .restart : .discover
    }
}

@MainActor
final class HandsBridge: NSObject, ObservableObject, HandsSending {
    static let shared = HandsBridge()

    private let serviceUUID = CBUUID(string: "6C690001-4C69-4C69-8C69-000000000001")
    private let commandUUID = CBUUID(string: "6C690002-4C69-4C69-8C69-000000000001")
    private let stateUUID = CBUUID(string: "6C690003-4C69-4C69-8C69-000000000001")

    @Published private(set) var connected = false
    /// True once CoreBluetooth is usable. The UI needs this to explain the
    /// difference between "Bluetooth is off" and "Joyride Hands not found yet".
    @Published private(set) var bluetoothReady = false
    /// Connection state, in words a person can act on. Never a debug line. The
    /// screen shows this and nothing else about Joyride Hands.
    @Published private(set) var status = "Looking for Joyride Hands…"
    /// The most recent command outcome, for the log only. Not shown on screen.
    private(set) var lastActivity = ""

    /// The board's buttons, when it reports them.
    var onStartRequested: (() -> Void)?
    var onEndRequested: (() -> Void)?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var command: CBCharacteristic?
    private var scanning = true
    private var retry: Task<Void, Never>?
    private var recovery: Task<Void, Never>?
    private struct Pending {
        let verb: String
        let id: UInt32
        var delivery: HandsDelivery?
    }
    /// At most one command is in flight: a second write could not be matched to
    /// its own acknowledgement, so `send` refuses instead of guessing.
    private var pending: Pending?
    private var face = "idle"
    private var channel: BoardChannel?
    private var challenge: Data?
    private var heartbeat: Task<Void, Never>?
    private var armed = false
    private var verified: UUID? {
        UserDefaults.standard.string(forKey: BoardEnrollment.identifier).flatMap(UUID.init(uuidString:))
    }
    var onControlLost: (() -> Void)?

    override init() {
        super.init()
        _ = BoardEnrollment.load()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var isReady: Bool { connected && peripheral != nil && command != nil }

    func start() {
        scanning = true
        scanIfReady()
    }

    /// Unlock and foreground notifications often arrive together. Give the
    /// existing handshake a chance to finish before replacing a stalled one.
    func recover() {
        guard scanning, !isReady, recovery == nil else { return }
        recovery = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.recovery = nil
            switch BoardRecovery.action(scanning: self.scanning, powered: self.central.state == .poweredOn,
                                        unlocked: UIApplication.shared.isProtectedDataAvailable,
                                        ready: self.isReady, attached: self.peripheral != nil) {
            case .wait: return
            case .discover: self.scanIfReady()
            case .restart: self.restartConnection()
            }
        }
    }

    private func restartConnection() {
        guard !isReady else { return }
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        clear()
        scanIfReady()
    }

    func stop() {
        scanning = false
        recovery?.cancel()
        recovery = nil
        retry?.cancel()
        retry = nil
        central.stopScan()
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        clear()
    }

    func showFace(_ mode: String) {
        face = mode
        if isReady { _ = transmit(5, Data(mode.utf8)) }
    }

    func setControl(_ enabled: Bool) {
        guard enabled != armed else { return }
        heartbeat?.cancel()
        heartbeat = nil
        armed = false
        pending = nil
        if !enabled {
            if connected { _ = transmit(3) }
            return
        }
        guard isReady, transmit(2) else { return }
        armed = true
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, let self, self.armed else { return }
                if !self.transmit(4) { self.setControl(false); self.onControlLost?(); return }
            }
        }
    }

    func send(_ packet: [String: Any], timeout: Duration) async -> HandsDelivery {
        guard pending == nil else { return .uncertain }
        guard let peripheral, isReady, armed, !Task.isCancelled else { return .uncertain }
        // The id has to be in the bytes that go on the wire, not added after: the
        // acknowledgement echoes it, and without it nothing can be matched.
        guard let encoded = HandsPacket.encode(packet,
                                               limit: min(491, peripheral.maximumWriteValueLength(for: .withResponse) - 21))
        else { return .refused("oversize") }
        let verb = encoded.packet["t"] as? String ?? "?"
        pending = Pending(verb: verb, id: encoded.id, delivery: nil)
        guard transmit(6, encoded.data) else { pending = nil; return .uncertain }
        let deadline = ContinuousClock.now + timeout
        while pending?.id == encoded.id, pending?.delivery == nil, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        // A cancelled wait or a lost link leaves the outcome unknown. It is never
        // turned into a success.
        guard pending?.id == encoded.id else { return .uncertain }
        let delivery = pending?.delivery ?? .uncertain
        pending = nil
        note("\(verb): \(Self.describe(delivery))")
        return delivery
    }

    private static func describe(_ delivery: HandsDelivery) -> String {
        switch delivery {
        case .sent: return "acknowledged"
        case .refused: return "refused"
        case .uncertain: return "not acknowledged"
        }
    }

    // MARK: - internals

    private func transmit(_ kind: UInt8, _ bytes: Data = Data()) -> Bool {
        guard let peripheral, let command, peripheral.state == .connected,
              let data = channel?.seal(Data([kind]) + bytes),
              data.count <= peripheral.maximumWriteValueLength(for: .withResponse) else { return false }
        peripheral.writeValue(data, for: command, type: .withResponse)
        return true
    }

    private func clear() {
        retry?.cancel()
        retry = nil
        let lost = connected
        connected = false
        setControl(false)
        channel = nil
        challenge = nil
        command = nil
        peripheral = nil
        pending = nil
        if lost { onControlLost?() }
    }

    private func receive(_ data: Data, from device: CBPeripheral) {
        guard peripheral === device else { return }
        if let challenge {
            guard data.count == 41, let key = BoardEnrollment.load() else { return }
            var link = BoardChannel(secret: key, phone: challenge, board: Data(data.prefix(16)))
            guard link.open(Data(data.dropFirst(16))) == Data("board".utf8) else {
                status = "Board verification failed"
                return
            }
            self.challenge = nil
            channel = link
            _ = transmit(1)
            return
        }
        guard let message = channel?.open(data),
              let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let type = object["t"] as? String else { return }
        if !connected {
            guard type == "ready" else { return }
            retry?.cancel()
            retry = nil
            UserDefaults.standard.set(device.identifier.uuidString, forKey: BoardEnrollment.identifier)
            connected = true
            status = "Ready"
            showFace(face)
            return
        }
        switch type {
        case "start": onStartRequested?()
        case "end": onEndRequested?()
        case "ack":
            guard let id = object["id"] as? NSNumber, let request = pending,
                  request.id == id.uint32Value, object["of"] as? String == request.verb else { return }
            pending?.delivery = object["ok"] as? Bool == true ? .sent :
                .refused(object["reason"] as? String ?? request.verb)
        default: break
        }
    }

    private func note(_ line: String) {
        lastActivity = line
        #if DEBUG
        NSLog("[joyride] hands: %@", line)
        #endif
    }

    private func scanIfReady() {
        guard scanning, central.state == .poweredOn, peripheral == nil else { return }
        guard UIApplication.shared.isProtectedDataAvailable else {
            status = "Unlock iPhone to reconnect"
            return
        }
        guard BoardEnrollment.load() != nil else {
            status = "Set up the board on your Mac"
            return
        }
        let known = verified.map { central.retrievePeripherals(withIdentifiers: [$0]) }
            ?? central.retrieveConnectedPeripherals(withServices: [serviceUUID])
        if let device = known.first {
            attach(device)
            return
        }
        status = "Looking for Joyride Hands…"
        central.scanForPeripherals(withServices: [serviceUUID])
    }

    private func attach(_ device: CBPeripheral) {
        guard scanning, peripheral == nil, verified == nil || verified == device.identifier else { return }
        central.stopScan()
        peripheral = device
        device.delegate = self
        status = "Connecting to Joyride Hands…"
        central.connect(device)
        // A board that never answers would otherwise scan forever in silence.
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, !self.connected else { return }
            self.restartConnection()
        }
    }
}

extension HandsBridge: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothReady = central.state == .poweredOn
            if !self.bluetoothReady { self.clear() }
            switch central.state {
            case .poweredOn:
                self.scanIfReady()
            case .unauthorized:
                self.status = "Bluetooth access is off for Joyride"
            case .poweredOff:
                self.status = "Bluetooth is off"
            case .unsupported:
                self.status = "This device has no Bluetooth"
            default:
                self.status = "Bluetooth is starting…"
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in self.attach(peripheral) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard self.peripheral === peripheral else { return }
            peripheral.discoverServices([self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            guard self.peripheral === peripheral else { return }
            self.clear()
            self.status = "Joyride Hands disconnected · reconnecting"
            self.scanIfReady()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            guard self.peripheral === peripheral else { return }
            self.clear()
            self.scanIfReady()
        }
    }
}

extension HandsBridge: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard self.peripheral === peripheral,
                  let service = peripheral.services?.first(where: { $0.uuid == self.serviceUUID }) else {
                self.status = "Joyride Hands has no command channel"
                return
            }
            peripheral.discoverCharacteristics([self.commandUUID, self.stateUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard self.peripheral === peripheral, service.uuid == self.serviceUUID,
                  let command = service.characteristics?.first(where: { $0.uuid == self.commandUUID }),
                  let state = service.characteristics?.first(where: { $0.uuid == self.stateUUID }) else {
                self.status = "Joyride Hands is missing a channel"
                return
            }
            self.command = command
            peripheral.setNotifyValue(true, for: state)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard self.peripheral === peripheral, characteristic.uuid == self.stateUUID,
                  error == nil, characteristic.isNotifying, self.command != nil else { return }
            guard let command = self.command else { return }
            let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
            self.challenge = nonce
            self.status = "Verifying board…"
            peripheral.writeValue(Data([0x4a]) + nonce, for: command, type: .withResponse)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        Task { @MainActor in
            guard characteristic.uuid == self.stateUUID else { return }
            self.receive(data, from: peripheral)
        }
    }
}
