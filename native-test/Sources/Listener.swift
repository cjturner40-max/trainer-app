import AVFoundation
import Speech

/// Listens the whole time using Apple's on-device speech recognition; no audio leaves the phone.
final class Listener: ObservableObject {
    @Published var on = false
    @Published var heard = ""
    @Published var level: Float = -80        // how loud the room is, in dB (0 is the loudest the mic can read)
    @Published var problem = ""
    var needsWake = false
    var onCommand: (Command, TimeInterval) -> Void = { _, _ in }   // the command, and how long ago speaking started
    var log: (String) -> Void = { _ in }

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var task: SFSpeechRecognitionTask?
    private let feed = Feed()
    private var session = 0                  // results from an older session are ignored
    private var began = Date(), lastWord = Date.distantPast, started = Date(), retries = 0
    private var watch: Timer?
    private var observers: [NSObjectProtocol] = []

    /// The audio thread writes here while the main thread swaps requests, so it's locked.
    private final class Feed {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?
        func swap(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); let old = request; request = r; lock.unlock(); old?.endAudio() }
        func add(_ b: AVAudioPCMBuffer) { lock.lock(); request?.append(b); lock.unlock() }
    }

    func start() {
        problem = ""
        SFSpeechRecognizer.requestAuthorization { speech in
            AVAudioApplication.requestRecordPermission { mic in
                DispatchQueue.main.async {
                    guard speech == .authorized, mic else { self.problem = "Allow Microphone and Speech Recognition for this app in iPhone Settings."; return }
                    guard let r = self.recognizer, r.supportsOnDeviceRecognition else { self.problem = "This iPhone can't recognize English speech on its own yet."; return }
                    self.on = true
                    self.observe()
                    self.startAudio()
                }
            }
        }
    }
    func stop() {
        on = false; session += 1
        watch?.invalidate(); task?.cancel(); task = nil; feed.swap(nil)
        engine.stop(); engine.inputNode.removeTap(onBus: 0)
        observers.forEach { NotificationCenter.default.removeObserver($0) }; observers = []
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        heard = ""
    }

    private func startAudio() {
        guard on else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
            try s.setActive(true)
            let input = engine.inputNode, format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain: "Listener", code: 0, userInfo: [NSLocalizedDescriptionKey: "no microphone available"]) }
            input.removeTap(onBus: 0)
            let feed = self.feed
            var last = Date.distantPast
            input.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
                feed.add(buffer)
                guard Date().timeIntervalSince(last) > 0.25 else { return }
                last = Date()
                let db = Listener.loudness(buffer)
                DispatchQueue.main.async { self?.level = db }
            }
            engine.prepare(); try engine.start()
            problem = ""; log("Listening")
            listen()
            watch?.invalidate()
            // Start fresh in quiet moments so the text never grows without end.
            watch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self, self.on, Date().timeIntervalSince(self.started) > 45, Date().timeIntervalSince(self.lastWord) > 3 else { return }
                self.listen()
            }
        } catch {
            problem = "Microphone problem: \(error.localizedDescription)"; log(problem)
        }
    }

    private func listen() {
        guard on, let recognizer else { return }
        session += 1; let mine = session
        task?.cancel()
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.requiresOnDeviceRecognition = true
        r.shouldReportPartialResults = true
        r.contextualStrings = Parser.hints
        feed.swap(r)
        started = Date(); lastWord = .distantPast
        task = recognizer.recognitionTask(with: r) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.on, mine == self.session else { return }
                if let result { self.retries = 0; self.take(result.bestTranscription.formattedString) }
                guard mine == self.session, error != nil || result?.isFinal == true else { return }
                if let error, (error as NSError).code != 1110 {      // 1110 only means nobody spoke
                    self.retries += 1
                    if self.retries > 3 { self.problem = "Having trouble listening: \(error.localizedDescription)"; self.log(self.problem) }
                }
                // A short wait keeps a repeating failure from spinning.
                DispatchQueue.main.asyncAfter(deadline: .now() + min(1, 0.1 * Double(self.retries))) { if mine == self.session { self.listen() } }
            }
        }
    }

    private func take(_ text: String) {
        guard !text.isEmpty, text != heard || lastWord == .distantPast else { return }
        problem = ""
        let now = Date()
        if now.timeIntervalSince(lastWord) > 1.5 { began = now }    // first word after a pause
        lastWord = now; heard = text
        let recent = text.split(separator: " ").suffix(12).joined(separator: " ")
        guard let c = Parser.parse(recent, needsWake: needsWake) else { return }
        log("Heard \"\(recent)\" → \(c.name)")
        onCommand(c, now.timeIntervalSince(began))
        listen()                            // clears the words so they can't trigger twice
    }

    private func observe() {
        let n = NotificationCenter.default
        observers.forEach { n.removeObserver($0) }
        observers = [
            n.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in self?.log("Audio device changed"); self?.startAudio() },
            n.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                if raw == AVAudioSession.InterruptionType.ended.rawValue { self?.log("Listening again after an interruption"); self?.startAudio() }
                else { self?.log("Listening interrupted") }
            }
        ]
    }

    private static func loudness(_ b: AVAudioPCMBuffer) -> Float {
        guard let d = b.floatChannelData?[0], b.frameLength > 0 else { return -80 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[i] * d[i] }
        return max(-80, 10 * log10(sum / Float(b.frameLength) + 1e-9))
    }
}
