import Foundation
import CoreBluetooth
import ActivityKit
import UserNotifications

enum ConnState { case disconnected, connecting, connected }

final class OBDManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var conn: ConnState = .disconnected {
        didSet { if conn != oldValue { pushActivity(force: true) } }
    }
    @Published var detail = "Deconectat"
    @Published var ecuOK = false
    @Published var coolant = -1
    @Published var voltage: Double? = nil
    @Published var paused = false
    @Published var terminalLog = ""

    var statusLine: String {
        if conn == .connected {
            return ecuOK ? "vLinker BM+ OK" : "vLinker BM+ OK · fără răspuns ECU"
        }
        return detail
    }

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var buffer = ""
    private var current = ""
    private var rawPending: String?
    private var initQueue: [String] = []
    private var queue: [String] = []
    private var lastSent = Date()
    private var lastResponse = Date()
    private var lastUpdate = Date.distantPast
    private var initStarted = false
    private var manualDisconnect = true
    private var watchdog: Timer?
    private var activity: Activity<OBDAttributes>?

    private let roundInterval = 0.8
    private var roundStart = Date.distantPast
    private var waiting = false

    private func log(_ text: String) {
        DispatchQueue.main.async {
            self.terminalLog += text + "\n"
            if self.terminalLog.count > 8000 {
                self.terminalLog = String(self.terminalLog.suffix(6000))
            }
        }
    }

    private func buildRound() -> [String] {
        ["0105", "ATRV"]
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        activity = Activity<OBDAttributes>.activities.first
        startWatchdog()
    }

    func connect() {
        manualDisconnect = false
        startScan()
    }

    func disconnect() {
        manualDisconnect = true
        central.stopScan()
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        resetSessionState()
        conn = .disconnected
        detail = "Deconectat"
        log("[BLE] Deconectat manual")
    }

    func toggleConnection() {
        if conn == .disconnected { connect() } else { disconnect() }
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !paused && conn == .connected {
            sendNext()
        }
    }

    private func resetSessionState() {
        writeChar = nil
        current = ""
        initQueue = []
        queue = []
        rawPending = nil
        initStarted = false
        waiting = false
        buffer = ""
        ecuOK = false
        coolant = -1
        voltage = nil
    }

    func startScan() {
        guard central.state == .poweredOn else {
            conn = .disconnected
            detail = "Bluetooth oprit"
            return
        }
        manualDisconnect = false
        conn = .connecting
        if let idStr = UserDefaults.standard.string(forKey: "adapterID"),
           let uuid = UUID(uuidString: idStr),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripheral = known
            known.delegate = self
            detail = "Conectare..."
            central.connect(known, options: nil)
        } else {
            detail = "Caut vLinker..."
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func reconnect() {
        UserDefaults.standard.removeObject(forKey: "adapterID")
        manualDisconnect = true
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        resetSessionState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.connect() }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            if !manualDisconnect { startScan() }
            else { conn = .disconnected; detail = "Deconectat" }
        } else {
            conn = .disconnected
            detail = "Bluetooth oprit"
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !manualDisconnect else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        let lower = name.lowercased()
        guard lower.contains("vlinker") || lower.contains("vgate") else { return }
        if let cur = peripheral, cur.state == .connected || cur.state == .connecting { return }
        c.stopScan()
        peripheral = p
        p.delegate = self
        conn = .connecting
        detail = "Conectare..."
        c.connect(p, options: nil)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        UserDefaults.standard.set(p.identifier.uuidString, forKey: "adapterID")
        c.stopScan()
        conn = .connecting
        detail = "Caut servicii..."
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        resetSessionState()
        conn = .disconnected
        if manualDisconnect {
            detail = "Deconectat"
            return
        }
        detail = "Reconectez..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard !self.manualDisconnect else { return }
            self.conn = .connecting
            c.connect(p, options: nil)
        }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard !manualDisconnect else { return }
        conn = .connecting
        detail = "Reîncerc..."
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard !self.manualDisconnect else { return }
            c.connect(p, options: nil)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] {
            let uuid = s.uuid.uuidString.uppercased()
            if uuid.count == 4 && uuid.hasPrefix("18") { continue }
            p.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let sUUID = s.uuid.uuidString.uppercased()
        for ch in s.characteristics ?? [] {
            if ch.properties.contains(.notify) || ch.properties.contains(.indicate) {
                p.setNotifyValue(true, for: ch)
            }
            let isPreferredService = sUUID.contains("FFF0") || sUUID.contains("FFE0") || sUUID.contains("BEEF")
            if ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse) {
                if writeChar == nil || isPreferredService {
                    writeChar = ch
                }
            }
        }
        if writeChar != nil && !initStarted {
            initStarted = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.beginInit() }
        }
    }

    private func beginInit() {
        detail = "Inițializare..."
        initQueue = ["ATZ", "ATE0", "ATL0", "ATS0", "ATH0", "ATSP6", "ATCAF1"]
        waiting = false
        sendNext()
    }

    func sendRaw(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        rawPending = trimmed
        if !waiting { sendNext() }
    }

    private func sendNext() {
        guard !paused, !waiting, let p = peripheral, let ch = writeChar, p.state == .connected else { return }
        var nextCmd: String?
        if let raw = rawPending {
            nextCmd = raw
            rawPending = nil
        } else if !initQueue.isEmpty {
            nextCmd = initQueue.removeFirst()
        } else if !queue.isEmpty {
            nextCmd = queue.removeFirst()
        } else if conn == .connected {
            let now = Date()
            if now.timeIntervalSince(roundStart) >= roundInterval {
                roundStart = now
                queue = buildRound()
                if !queue.isEmpty { nextCmd = queue.removeFirst() }
            }
        }
        guard let cmd = nextCmd else { return }
        current = cmd
        waiting = true
        lastSent = Date()
        let payload = (cmd + "\r").data(using: .utf8)!
        let writeType: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(payload, for: ch, type: writeType)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let data = ch.value, let str = String(data: data, encoding: .utf8) else { return }
        buffer += str
        while let promptRange = buffer.range(of: ">") {
            let rawChunk = String(buffer[..<promptRange.lowerBound])
            buffer = String(buffer[promptRange.upperBound...])
            let cleaned = rawChunk
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            log("< \(cleaned)")
            handleResponse(cleaned, for: current)
            waiting = false
            lastResponse = Date()
            sendNext()
        }
    }

    private func handleResponse(_ resp: String, for cmd: String) {
        let compact = resp.replacingOccurrences(of: " ", with: "").uppercased()
        if initQueue.isEmpty && conn != .connected && !cmd.isEmpty {
            conn = .connected
            detail = "Conectat"
        }
        guard !compact.isEmpty,
              !compact.contains("NODATA"),
              !compact.contains("ERROR"),
              !compact.contains("STOPPED"),
              !compact.contains("UNABLETOCONNECT") else { return }

        if cmd == "0105" {
            if let val = extractByte(after: "4105", in: compact) {
                coolant = val - 40
                ecuOK = true
                pushActivity(force: false)
            }
            return
        }
        if cmd == "ATRV" {
            let cleaned = compact.replacingOccurrences(of: "V", with: "")
            if let v = Double(cleaned) {
                voltage = v
                pushActivity(force: false)
            }
            return
        }
    }

    private func extractByte(after marker: String, in hex: String) -> Int? {
        guard let range = hex.range(of: marker) else { return nil }
        let start = range.upperBound
        guard hex.distance(from: start, to: hex.endIndex) >= 2 else { return nil }
        let end = hex.index(start, offsetBy: 2)
        return Int(hex[start..<end], radix: 16)
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let now = Date()
            if self.waiting {
                let timeout = self.current == "ATZ" ? 3.5 : 2.0
                if now.timeIntervalSince(self.lastSent) > timeout {
                    self.waiting = false
                    self.sendNext()
                }
            } else if self.conn == .connected && !self.paused {
                self.sendNext()
            }
            if self.ecuOK && now.timeIntervalSince(self.lastResponse) > 5.0 { self.ecuOK = false }
        }
    }

    func startActivity() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if activity != nil { pushActivity(force: true); return }
        let state = OBDAttributes.ContentState(coolant: coolant, voltage: voltage, connected: conn == .connected)
        do {
            activity = try Activity.request(
                attributes: OBDAttributes(name: "BMW TempMon"),
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
        } catch {
            log("[LiveActivity] \(error.localizedDescription)")
        }
    }

    func pushActivity(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastUpdate) >= 1.0 else { return }
        lastUpdate = now
        guard let act = activity else { return }
        let state = OBDAttributes.ContentState(coolant: coolant, voltage: voltage, connected: conn == .connected)
        Task { await act.update(ActivityContent(state: state, staleDate: nil)) }
    }
}
