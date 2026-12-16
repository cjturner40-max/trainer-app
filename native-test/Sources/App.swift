import AudioToolbox
import SwiftUI
import UIKit

@main
struct TrainerTestApp: App {
    var body: some Scene { WindowGroup { RootView() } }
}

final class Model: ObservableObject {
    @Published var ride = Ride(ftp: Model.ftp)
    /// Saved on the phone; wattages follow it.
    static var ftp: Int { UserDefaults.standard.object(forKey: "ftp") as? Int ?? 230 }
    @Published var riding = false
    @Published var note = ""
    @Published var counts: [String: Int] = [:]
    @Published var lines: [String] = []
    let trainer = Trainer(), listener = Listener()
    private var clock: Timer?, last = Date()

    init() {
        trainer.log = { [weak self] in self?.add($0) }
        listener.log = { [weak self] in self?.add($0) }
        // A connection made mid-ride picks up the current target.
        trainer.onReady = { [weak self] in if let self, self.riding { self.trainer.setGoal(self.ride.step.watts) } }
        listener.onCommand = { [weak self] c, ago in self?.run(c, ago: ago, spoken: true) }
    }

    func start() {
        ride = Ride(ftp: Model.ftp); riding = true; note = ""; last = Date(); add("Ride started, FTP \(ride.ftp)")
        trainer.setGoal(ride.step.watts)
        clock?.invalidate()
        clock = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
    }
    private func tick() {
        let now = Date()
        // Targets go out only when the step changes or a command comes in, never on every tick, so an error or another
        // device taking over isn't silently overridden.
        if ride.tick(now.timeIntervalSince(last)) { add("Now on \(ride.step.name)"); trainer.setGoal(ride.step.watts) }
        last = now
    }
    func stop() { clock?.invalidate(); clock = nil; riding = false; add("STOP pressed"); trainer.stop() }

    func run(_ c: Command, ago: Double = 0, spoken: Bool = false) {
        if spoken { counts[c.name, default: 0] += 1; AudioServicesPlaySystemSound(1057) }
        guard riding else { note = spoken ? "Heard: \(c.name)" : ""; return }
        note = ride.apply(c, ago: ago)
        add(note + (spoken ? String(format: " (spoke %.1f s before)", ago) : " (tapped)"))
        trainer.setGoal(ride.step.watts)
    }
    func add(_ t: String) {
        lines.append("\(Date().formatted(date: .omitted, time: .standard)) \(t)")
        if lines.count > 500 { lines.removeFirst(100) }
    }
    var report: String {
        let d = UIDevice.current
        return "Trainer Test report\n\(d.model), iOS \(d.systemVersion)\nCommands heard: "
            + counts.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ") + "\n\n" + lines.joined(separator: "\n")
    }
}

struct RootView: View {
    @StateObject private var model = Model()
    var body: some View { MainView(model: model, trainer: model.trainer, listener: model.listener) }
}

struct MainView: View {
    @ObservedObject var model: Model
    @ObservedObject var trainer: Trainer
    @ObservedObject var listener: Listener
    @AppStorage("wake") private var wake = false
    @AppStorage("ftp") private var ftp = 230
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { ridePanel; voicePanel; trainerPanel; logPanel }.padding()
            }
            Button { model.stop() } label: { Text("STOP").font(.title.bold()).frame(maxWidth: .infinity, minHeight: 64) }
                .buttonStyle(.borderedProminent).tint(.red).padding()
        }
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; listener.needsWake = wake }
        .onChange(of: wake) { _, v in listener.needsWake = v }
        .onChange(of: phase) { _, p in
            if p == .background { model.add("Left the app") }
            if p == .active { model.add("App on screen") }
        }
    }

    private var ridePanel: some View {
        let r = model.ride
        return VStack(alignment: .leading, spacing: 10) {
            HStack { Text(r.step.name).font(.title2.bold()); Spacer(); Text("Step \(r.index + 1) of \(r.steps.count)").foregroundStyle(.secondary) }
            HStack(alignment: .firstTextBaseline) {
                Text("\(r.step.watts) W").font(.system(size: 56, weight: .bold)); Spacer()
                Text(String(format: "%d:%02d", Int(r.left.rounded(.up)) / 60, Int(r.left.rounded(.up)) % 60)).font(.system(size: 44, weight: .bold)).monospacedDigit()
            }
            Text("Trainer: \(trainer.power.map { "\($0) W" } ?? "–") · \(trainer.cadence.map { "\(Int($0)) rpm" } ?? "–")").foregroundStyle(.secondary)
            if !model.note.isEmpty { Text(model.note).font(.headline).foregroundStyle(.green) }
            if model.riding {
                HStack {
                    Button("−10 W") { model.run(.watts(-10)) }; Button("+10 W") { model.run(.watts(10)) }
                    Button("+1 min") { model.run(.addTime(60)) }; Button("Next step") { model.run(.nextStep) }
                }.buttonStyle(.bordered).controlSize(.large).lineLimit(1).minimumScaleFactor(0.7)
                HStack {
                    Button("Go back") { model.run(.goBack) }; Button("Break") { model.run(.rest(Parser.restSeconds)) }
                    Menu("Add a set") {
                        ForEach(NamedSet.allCases, id: \.self) { s in Button("\(s.rawValue) · \(s.watts(ftp: r.ftp)) W") { model.run(.add(s)) } }
                    }
                }.buttonStyle(.bordered).controlSize(.large).lineLimit(1).minimumScaleFactor(0.7)
            } else {
                Stepper("FTP \(ftp) W", value: $ftp, in: 100...400, step: 5)
                    .onChange(of: ftp) { _, v in model.ride = Ride(ftp: v) }
                Button { model.start() } label: { Text("Start practice ride").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                Text("Works without the trainer too.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var voicePanel: some View {
        GroupBox("Voice") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Listen", isOn: Binding(get: { listener.on }, set: { $0 ? listener.start() : listener.stop() }))
                Toggle("Only after the word \"trainer\"", isOn: $wake)
                Text("Say: one more minute · 30 more seconds · next step · go back · add a hill rep · add a VO2 · add a threshold · add a 30/30 · give me a break · 30 second breather · ten watts more").font(.footnote).foregroundStyle(.secondary)
                if listener.on {
                    Text("Room noise: \(Int(listener.level)) dB").font(.footnote).monospacedDigit()
                    Text(listener.heard.isEmpty ? "Listening…" : String(listener.heard.suffix(80)))
                }
                if !listener.problem.isEmpty { Text(listener.problem).foregroundStyle(.orange) }
                ForEach(model.counts.sorted { $0.key < $1.key }, id: \.key) { k, n in
                    HStack { Text(k); Spacer(); Text("heard \(n)×").monospacedDigit() }.font(.footnote)
                }
            }
        }
    }

    private var trainerPanel: some View {
        GroupBox("Trainer") {
            VStack(alignment: .leading, spacing: 10) {
                if !trainer.message.isEmpty { Text(trainer.message) }
                switch trainer.link {
                case .off: Button("Find my trainer") { trainer.scan() }
                case .scanning: ForEach(trainer.found, id: \.identifier) { p in Button(p.name ?? "Unnamed device") { trainer.connect(p) } }
                case .connecting, .ready: Button("Disconnect") { trainer.disconnect() }
                }
                Text("Limited to \(Safety.floor)–\(Safety.ceiling) W.").font(.footnote).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Copy report") { UIPasteboard.general.string = model.report; model.note = "Report copied" }
            Text(model.lines.suffix(15).joined(separator: "\n")).font(.caption.monospaced()).foregroundStyle(.secondary)
        }
    }
}
