import CoreBluetooth
import Foundation

/// Talks to the KICKR. Everything here runs on the main queue.
final class Trainer: NSObject, ObservableObject {
    enum Link: Equatable { case off, scanning, connecting, ready }

    @Published var link = Link.off
    @Published var found: [CBPeripheral] = []
    @Published var power: Int?
    @Published var cadence: Double?
    @Published var commanded: Int?
    @Published var message = ""
    var log: (String) -> Void = { _ in }
    var onReady: () -> Void = {}

    private let ftms = CBUUID(string: "1826"), cps = CBUUID(string: "1818")
    private let bikeData = CBUUID(string: "2AD2"), control = CBUUID(string: "2AD9"), status = CBUUID(string: "2ADA")
    private let powerRange = CBUUID(string: "2AD8"), powerMeter = CBUUID(string: "2A63")

    private var central: CBCentralManager?
    private var bike: CBPeripheral?
    private var controlPoint: CBCharacteristic?
    private var sawBikeData = false, sawPowerMeter = false, wantsScan = false, refused = false
    private var trainerMin = 0, trainerMax = Safety.ceiling
    private var cadenceAt = Date.distantPast
    private var goal: Int?
    private var climb: Timer?
    private var recent: [(watts: Int, at: Date)] = []

    private struct Write { let bytes: Data; let name: String; let done: (String?) -> Void }   // done(nil) means success
    private var queue: [Write] = []
    private var inFlight: Write?
    private var timeout: Timer?

    // MARK: Connecting

    func scan() {
        wantsScan = true; found = []; link = .scanning; say("Looking for your trainer…")
        if central == nil { central = CBCentralManager(delegate: self, queue: nil) } else { startScan() }
    }
    private func startScan() {
        guard wantsScan, let central else { return }
        switch central.state {
        case .poweredOn: central.scanForPeripherals(withServices: [ftms, cps])
        case .unauthorized: link = .off; say("Bluetooth isn't allowed. Turn it on for this app in iPhone Settings.")
        case .poweredOff: link = .off; say("Bluetooth is off.")
        default: break
        }
    }
    func connect(_ p: CBPeripheral) {
        wantsScan = false; central?.stopScan()
        bike = p; p.delegate = self; link = .connecting
        refused = false; sawBikeData = false; sawPowerMeter = false; trainerMin = 0; trainerMax = Safety.ceiling
        say("Connecting to \(p.name ?? "trainer")…")
        central?.connect(p)
    }
    /// Releases the resistance first, then disconnects.
    func disconnect() {
        guard let bike else { return }
        if controlPoint == nil { central?.cancelPeripheralConnection(bike) }
        else { stop { [weak self] in self?.central?.cancelPeripheralConnection(bike) } }
    }

    // MARK: Targets

    func setGoal(_ watts: Int) {
        guard link == .ready else { return }
        let w = Safety.clamp(watts, trainerMin: trainerMin, trainerMax: trainerMax)
        guard w != goal else { return }
        goal = w; log("Target \(w) W")
        step()
        climb?.invalidate()
        climb = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.step() }
    }
    private func step() {
        guard let goal, inFlight == nil, queue.isEmpty else { return }
        let fresh = Date().timeIntervalSince(cadenceAt) < 3 ? cadence : nil
        guard let next = Safety.next(from: commanded, to: goal, cadence: fresh) else {
            if commanded == goal { climb?.invalidate(); climb = nil } else { say("Holding. Pedal at \(Int(Safety.minCadence))+ rpm to climb.") }
            return
        }
        let w = Safety.clamp(next, trainerMin: trainerMin, trainerMax: trainerMax)
        remember(w)
        send(FTMS.setPower(w), "Set \(w) W") { [weak self] error in
            guard let self else { return }
            if let error { self.halt(); self.say("\(error). Press STOP.") }
            else if self.goal != nil { self.commanded = w; self.say(w == goal ? "Holding \(w) W" : "Climbing to \(goal) W…") }
        }
    }
    private func halt() { climb?.invalidate(); climb = nil; goal = nil }
    private func remember(_ w: Int) {
        recent = recent.filter { Date().timeIntervalSince($0.at) < 5 } + [(w, Date())]
    }

    /// Drops everything waiting, eases to the floor, then releases ERG.
    func stop(then: @escaping () -> Void = {}) {
        halt()
        queue.forEach { $0.done("Cancelled") }; queue = []
        guard controlPoint != nil else { then(); return }
        let low = Safety.clamp(Safety.floor, trainerMin: trainerMin, trainerMax: trainerMax)
        remember(low); say("Stopping…")
        var eased = false
        send(FTMS.setPower(low), "Ease to \(low) W") { eased = $0 == nil }
        send(FTMS.release, "Release resistance") { [weak self] error in
            if error == nil { self?.commanded = nil; self?.say("Stopped. Resistance released.") }
            else if eased { self?.commanded = low; self?.say("Dropped to \(low) W, but still holding power.") }
            else { self?.say("STOP didn't get through. Stop pedaling and unplug the trainer.") }
            then()
        }
    }

    // MARK: One write at a time; each waits for the trainer's answer

    private func send(_ bytes: Data, _ name: String, _ done: @escaping (String?) -> Void) {
        queue.append(Write(bytes: bytes, name: name, done: done)); pump()
    }
    private func pump() {
        guard inFlight == nil, !queue.isEmpty, let bike, let controlPoint else { return }
        let w = queue.removeFirst()
        inFlight = w
        timeout = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in self?.finish("\(w.name): no answer from the trainer") }
        bike.writeValue(w.bytes, for: controlPoint, type: .withResponse)
    }
    private func finish(_ error: String?) {
        guard let w = inFlight else { return }
        timeout?.invalidate(); inFlight = nil
        log(error ?? "\(w.name): OK")
        w.done(error)
        pump()
    }
    private func say(_ t: String) { if message != t { message = t; log(t) } }
}

extension Trainer: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ c: CBCentralManager) { startScan() }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        if !found.contains(where: { $0.identifier == p.identifier }) { found.append(p); log("Found \(p.name ?? "unnamed")") }
    }
    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) { p.discoverServices([ftms, cps]) }
    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        link = .off; say("Couldn't connect: \(error?.localizedDescription ?? "unknown reason")")
    }
    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        halt()
        let waiting = queue; queue = []
        finish("Disconnected"); waiting.forEach { $0.done("Disconnected") }
        controlPoint = nil; bike = nil; commanded = nil; power = nil; cadence = nil; link = .off
        if !refused { say(error == nil ? "Disconnected." : "Connection lost. The trainer may keep its last target, so ease off.") }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p.services?.contains(where: { $0.uuid == ftms }) == true else { refuse("That device doesn't offer trainer control (FTMS).") ; return }
        p.services?.forEach { p.discoverCharacteristics(nil, for: $0) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let found = s.characteristics ?? []
        if s.uuid == cps {
            if let m = found.first(where: { $0.uuid == powerMeter }) { p.setNotifyValue(true, for: m) }
            return
        }
        guard s.uuid == ftms else { return }
        // Never send commands to a treadmill or anything else.
        guard let data = found.first(where: { $0.uuid == bikeData }), let cp = found.first(where: { $0.uuid == control }) else {
            refuse("That device isn't a controllable bike trainer, so nothing was sent to it."); return
        }
        p.setNotifyValue(true, for: data); sawBikeData = true
        if let r = found.first(where: { $0.uuid == powerRange }) { p.readValue(for: r) }
        if let st = found.first(where: { $0.uuid == status }) { p.setNotifyValue(true, for: st) }
        p.setNotifyValue(true, for: cp)     // last: control is requested once this is on
    }
    private func refuse(_ why: String) { refused = true; say(why); if let bike { central?.cancelPeripheralConnection(bike) } }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        guard ch.uuid == control, sawBikeData, controlPoint == nil else { return }
        if let error { refuse("Trainer refused control: \(error.localizedDescription)"); return }
        controlPoint = ch
        send(FTMS.requestControl, "Request control") { [weak self] error in
            guard let self else { return }
            if let error { self.refuse(error); return }
            self.send(FTMS.start, "Start") { [weak self] _ in self?.link = .ready; self?.say("Connected. Start pedaling."); self?.onReady() }
        }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        if let error, ch.uuid == control { finish("\(inFlight?.name ?? "Command"): \(error.localizedDescription)") }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard error == nil, let d = ch.value else { return }
        let b = [UInt8](d)
        switch ch.uuid {
        case bikeData:
            let v = FTMS.bike(d)
            if let c = v.cadence { cadence = c; cadenceAt = Date() }
            if !sawPowerMeter, let w = v.power { power = w }
        case powerMeter:
            if let w = FTMS.int16(d, 2) { sawPowerMeter = true; power = w }
        case powerRange:
            if let lo = FTMS.int16(d, 0), let hi = FTMS.int16(d, 2) {
                log("Trainer power range \(lo)–\(hi) W")
                if lo > hi || hi < Safety.floor || lo > Safety.ceiling { refuse("The trainer reported an unusable power range.") } else { trainerMin = lo; trainerMax = hi }
            }
        case control:
            guard b.count >= 3, b[0] == 0x80, let w = inFlight, w.bytes.first == b[1] else { return }
            finish(b[2] == 1 ? nil : "\(w.name): trainer said no (code \(b[2]))")
        case status:
            if b.first == 0xFF { halt(); link = .connecting; say("Another device took control of the trainer. Disconnect and reconnect.") }
            else if b.first == 0x08, let w = FTMS.int16(d, 1), !recent.contains(where: { $0.watts == w }) {
                halt(); commanded = w; say("Something else set the trainer to \(w) W.")
            }
        default: break
        }
    }
}
