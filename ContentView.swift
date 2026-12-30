import SwiftUI
import CoreBluetooth
import UIKit

// BLE proxy for the T-Embed (BRUCE-BLE, service fff0, notify fff1, write fff2).
// Polls the queue at https://ble.judasset.com.br/next, executes jobs on the
// T-Embed over BLE and posts results back. No Mac needed to build: GitHub
// Actions (macos-latest) produces an unsigned .ipa; SideStore signs it on-device.

@main
struct BLEProxyApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class QueueClient {
    let base = "https://ble.judasset.com.br"
    var token: String

    init(token: String) { self.token = token }

    func request(_ method: String, _ path: String, body: [String: Any]? = nil) async -> Data? {
        var req = URLRequest(url: URL(string: base + path)!)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: "X-Proxy-Token")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do { return try await URLSession.shared.data(for: req).0 } catch { return nil }
    }

    func nextJob() async -> [String: Any]? {
        guard let data = await request("GET", "/next"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["id"] as? Int, let cmd = obj["cmd"] as? String else { return nil }
        return ["id": id, "cmd": cmd]
    }

    @discardableResult
    func postResult(id: Int, output: String, ok: Bool) async -> Bool {
        for _ in 0..<3 {
            if await request("POST", "/result", body: ["id": id, "output": output, "ok": ok]) != nil {
                return true
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return false
    }
}

final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let serviceUUID = CBUUID(string: "FFF0")
    let txUUID = CBUUID(string: "FFF1") // notify
    let rxUUID = CBUUID(string: "FFF2") // write

    private var central: CBCentralManager!
    private(set) var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var rxChar: CBCharacteristic?
    var onNotify: ((Data) -> Void)?
    var onStatus: ((String) -> Void)?
    var onWriteResult: ((Bool) -> Void)?

    var isReady: Bool { txChar?.isNotifying == true && rxChar != nil }

    override init() {
        super.init()
        // Restore the BLE link when iOS relaunches the app in the background.
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "com.bleproxy.central"])
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for p in peripherals {
                p.delegate = self
                peripheral = p
                if p.state == .connected { p.discoverServices([serviceUUID]) }
            }
        }
        onStatus?("Estado BLE restaurado em segundo plano")
    }

    func start() {
        if central.state == .poweredOn { scan() }
    }

    private func scan() {
        onStatus?("Procurando BRUCE-BLE...")
        central.scanForPeripherals(withServices: [serviceUUID])
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { scan() } else { onStatus?("Bluetooth: \(central.state.rawValue)") }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if peripheral.name == "BRUCE-BLE" || (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.contains(serviceUUID) == true {
            central.stopScan()
            peripheral.delegate = self
            self.peripheral = peripheral
            central.connect(peripheral)
            onStatus?("Conectando em \(peripheral.name ?? "BRUCE-BLE")...")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onStatus?("Conectado. Descobrindo serviços...")
        peripheral.discoverServices([serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        onStatus?("Falha ao conectar: \(error?.localizedDescription ?? "?")")
        scan()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        txChar = nil; rxChar = nil
        onStatus?("Desconectado. Reconectando...")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.scan() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
            onStatus?("Serviço fff0 não encontrado"); return
        }
        peripheral.discoverCharacteristics([txUUID, rxUUID], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for ch in service.characteristics ?? [] {
            if ch.uuid == txUUID { txChar = ch; peripheral.setNotifyValue(true, for: ch) }
            if ch.uuid == rxUUID { rxChar = ch }
        }
        if isReady { onStatus?("Pronto: BRUCE-BLE conectado (fff0)") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == txUUID else { return }
        if characteristic.isNotifying {
            if isReady { onStatus?("Pronto: BRUCE-BLE conectado (fff0)") }
        } else {
            onStatus?("Notify desligado (erro: \(error?.localizedDescription ?? "ok")) — reinscrevendo")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == txUUID, let data = characteristic.value {
            onNotify?(data)
        }
    }

    func write(_ text: String) {
        guard let rxChar else { return }
        // With response: the first write after a background wake is silently
        // dropped while the link layer resumes; the callback lets the engine
        // retry instead of waiting 10-30s for a reply that never comes.
        peripheral?.writeValue(Data(text.utf8), for: rxChar, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        onWriteResult?(error == nil)
    }
}

struct ContentView: View {
    @StateObject private var ble = BLEManager()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("proxyToken") private var token = ""
    @State private var status = "Aguardando Bluetooth..."
    @State private var log = ""
    @State private var engine: Engine?

    var body: some View {
        NavigationStack {
            Form {
                Section("Proxy BLE — T-Embed") {
                    Text(status)
                    TextField("X-Proxy-Token", text: $token).textFieldStyle(.roundedBorder)
                    Button("Conectar / reconectar") { ble.start() }
                }
                Section("Últimas execuções") {
                    Text(log.isEmpty ? "Nenhuma ainda." : log).font(.footnote)
                }
            }
            .navigationTitle("BLE Proxy")
            .onAppear {
                ble.onStatus = { status = $0 }
                ble.start()
                startEngine()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { startEngine() }
            }
            .onChange(of: token) { _, _ in startEngine() }
        }
    }

    private func startEngine() {
        guard !token.isEmpty else { return }
        // Create once: a second Engine would overwrite ble.onNotify, so
        // notifies land in a buffer nobody waits on and jobs expire empty.
        if engine == nil {
            engine = Engine(ble: ble, token: token) { line in
                DispatchQueue.main.async { log = (line + "\n" + log).prefix(2000).description }
            }
        }
        engine?.start()
    }
}

final class Engine {
    let ble: BLEManager
    let queue: QueueClient
    let log: (String) -> Void
    private var timer: Timer?
    private var busy = false
    private var buffer = Data()
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    // Keep the process alive while a job is in flight: without this iOS
    // suspends the app mid-wait (timer + Task.sleep stop) and the result is
    // posted empty. The assertion buys ~30s of background execution, enough
    // for every query and for wifi pmkid/handshake windows.
    private func beginBG() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "ble-job") { [weak self] in
            self?.endBG()
        }
    }

    private func endBG() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    // Results that could not be posted (app suspended / link lost) are kept in
    // UserDefaults and retried on the next poll, so a finished job never turns
    // into an empty `error`.
    private func stashPending(id: Int, output: String, ok: Bool) {
        var arr = UserDefaults.standard.array(forKey: "pendingPosts") as? [[String: Any]] ?? []
        arr.append(["id": id, "output": output, "ok": ok])
        UserDefaults.standard.set(arr, forKey: "pendingPosts")
    }

    private func flushPendingPosts() async {
        guard let arr = UserDefaults.standard.array(forKey: "pendingPosts") as? [[String: Any]],
              !arr.isEmpty else { return }
        var left: [[String: Any]] = []
        for item in arr {
            let id = item["id"] as? Int ?? -1
            let out = item["output"] as? String ?? ""
            let ok = item["ok"] as? Bool ?? false
            if id > 0, await queue.postResult(id: id, output: out, ok: ok) {
                log("Job \(id) pending result flushed")
            } else {
                left.append(item)
            }
        }
        UserDefaults.standard.set(left, forKey: "pendingPosts")
    }

    // Firmware heartbeat: the T-Embed notifies this every 20s while a central
    // is connected. In the background the 3s Timer is suspended, so each
    // heartbeat wakes the app and triggers one queue poll during the window.
    static let heartbeat = Data("BRUCE-BLE alive\n".utf8)

    init(ble: BLEManager, token: String, log: @escaping (String) -> Void) {
        self.ble = ble
        self.queue = QueueClient(token: token)
        self.log = log
        ble.onNotify = { [weak self] data in
            guard let self else { return }
            if data == Self.heartbeat {
                Task { @MainActor in await self.poll() }
                return
            }
            self.log("notify: \(String(data: data, encoding: .utf8) ?? "?")")
            self.buffer.append(data)
        }
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.poll() }
        }
    }

    // CoreBluetooth calls must run on the manager's queue (.main); writes from a
    // background Task are silently dropped.
    @MainActor func poll() async {
        guard !busy else { return }
        guard ble.isReady, ble.peripheral?.state == .connected else {
            // Link dropped while suspended: the heartbeat that woke us was
            // queued before the drop. Rescan; the delegate chain reconnects
            // in background (bluetooth-central). Next heartbeat polls again.
            ble.start()
            return
        }
        await flushPendingPosts()
        guard let job = await queue.nextJob(), let id = job["id"] as? Int, let cmd = job["cmd"] as? String else { return }
        busy = true
        beginBG()
        buffer = Data()
        log("Job \(id): \(cmd)")
        let ok = await writeConfirmed(cmd)
        log("Job \(id) write ok=\(ok) ready=\(ble.isReady) state=\(ble.peripheral?.state.rawValue)")
        guard ok else {
            await queue.postResult(id: id, output: "", ok: false)
            busy = false
            endBG()
            return
        }
        await waitForOutput(Self.waitSeconds(for: cmd))
        log("Job \(id) buffer=\(buffer.count)B \(String(data: buffer, encoding: .utf8) ?? "?")")
        if buffer.isEmpty, Self.isQuery(cmd), await writeConfirmed(cmd) {
            // The notify may have been lost with the link; one more write.
            log("Job \(id) retry write")
            await waitForOutput(10)
        }
        // Defense in depth: drop any heartbeat lines that arrived merged
        // with job output (the handler already filters exact heartbeat chunks).
        let out = Self.stripHeartbeats(String(data: buffer, encoding: .utf8) ?? "")
        log("Job \(id) -> \(out.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
        let okJob = !out.isEmpty && !out.hasPrefix("ERR")
        if !(await queue.postResult(id: id, output: out, ok: okJob)) {
            stashPending(id: id, output: out, ok: okJob)
            log("Job \(id) result stashed (post failed)")
        }
        busy = false
        endBG()
    }

    private func waitForOutput(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        var lastChunk = Date()
        var lastSize = 0
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if buffer.count != lastSize {
                lastSize = buffer.count
                lastChunk = Date()
            } else if !buffer.isEmpty, buffer.last == 0x0A, Date().timeIntervalSince(lastChunk) > 1.2,
                      Self.isFinalLine(String(data: buffer, encoding: .utf8) ?? "") {
                break
            }
        }
    }

    // Idle break only on a summary line: heartbeats keep the buffer
    // non-empty, and a dropped BLE link must not end the wait early.
    private static func isFinalLine(_ s: String) -> Bool {
        guard let last = s.split(separator: "\n").last else { return false }
        return last.hasPrefix("OK ") || last.hasPrefix("ERR ") ||
               last == "pong" || last == "END" || last.hasPrefix("BRUCE-BLE")
    }

    // Second write only for queries: safe to duplicate, unlike tx/record/scan.
    private static func isQuery(_ cmd: String) -> Bool {
        let parts = cmd.split(separator: " ")
        switch parts.first {
        case "ping", "status", "ls", "cat", "help": return true
        case "wifi":
            return parts.dropFirst().first == "status" || parts.dropFirst().first == "disconnect"
        default: return false
        }
    }

    // Write and await the didWriteValueFor callback; retry once on failure
    // or 3s timeout (first write after a background wake is often dropped).
    private func writeConfirmed(_ text: String) async -> Bool {
        for _ in 0..<2 {
            guard ble.isReady, ble.peripheral?.state == .connected else { return false }
            let ok = await withCheckedContinuation { cont in
                var resumed = false
                let resume: (Bool) -> Void = { v in
                    if !resumed { resumed = true; cont.resume(returning: v) }
                }
                ble.onWriteResult = resume
                ble.write(text)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { resume(false) }
            }
            if ok { return true }
        }
        return false
    }

    static func stripHeartbeats(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0 != "BRUCE-BLE alive" }
            .joined(separator: "\n")
    }

    static func waitSeconds(for cmd: String) -> TimeInterval {
        let parts = cmd.split(separator: " ")
        switch parts.first {
        case "record": return TimeInterval(Int(parts.dropFirst(2).first ?? "10") ?? 10) + 8
        case "scan": return 75
        case "nrf24":
            switch parts.dropFirst().first ?? "" {
            case "spectrum", "rx": return TimeInterval(Int(parts.dropFirst(3).first ?? "5") ?? 5) + 8
            default: return 15 // tx
            }
        case "tx": return 25
        case "wifi":
            switch parts.dropFirst().first ?? "" {
            case "connect": return 25 // 15s firmware poll + margin
            default: return 45 // scan (20s firmware cap) / status / disconnect / beacon grace
            }
        default: return 10
        }
    }
}
