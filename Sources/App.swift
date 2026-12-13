import UIKit
import WebKit
import Speech
import AVFoundation

// Voice Chess — native shell.
// The game (rules, Stockfish engine, move parser, interface) is the bundled index.html.
// This file gives it what a web page can't have on iPhone: Apple's speech recognition
// for the microphone and Apple's voices for speaking moves out loud.

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = ChessViewController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

/// Avoids a retain cycle between WKUserContentController and the view controller.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

final class ChessViewController: UIViewController, WKScriptMessageHandler, AVSpeechSynthesizerDelegate {

    private var web: WKWebView!
    private let bg = UIColor(red: 15/255, green: 17/255, blue: 21/255, alpha: 1)

    // speech out
    private let synth = AVSpeechSynthesizer()
    private var utteranceIds: [ObjectIdentifier: String] = [:]

    // speech in: own voice detection + Whisper on the phone, Apple's recognizer as a second opinion
    private let audioEngine = AVAudioEngine()
    private let whisper = WhisperEngine()
    private var recId: String?
    private var collecting = false
    private var lang = "en-US"
    private var prompt = ""
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    private var preRoll: [Float] = []
    private var samples: [Float] = []
    private var inSpeech = false
    private var noise: Float = 0
    private var threshold: Float = 0.02
    private var loudChunks = 0
    private var quiet: Double = 0
    private var heardTime: Double = 0
    private var waitTime: Double = 0
    // Apple
    private var sfRecognizer: SFSpeechRecognizer?
    private var sfRequest: SFSpeechAudioBufferRecognitionRequest?
    private var sfTask: SFSpeechRecognitionTask?
    private var appleAlts: [String] = []
    private var appleFinal = false

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = bg
        configureAudioSession()
        synth.delegate = self

        let ucc = WKUserContentController()
        if let url = Bundle.main.url(forResource: "shim", withExtension: "js"),
           let js = try? String(contentsOf: url, encoding: .utf8) {
            ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        ucc.add(WeakHandler(self), name: "native")

        let cfg = WKWebViewConfiguration()
        cfg.userContentController = ucc
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        web = WKWebView(frame: view.bounds, configuration: cfg)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.isOpaque = false
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        web.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(web)

        if let model = Bundle.main.path(forResource: "ggml-small-q5_1", ofType: "bin") {
            whisper.load(path: model) { ok in NSLog("Whisper model loaded: \(ok)") }
        }

        if let url = Bundle.main.url(forResource: "index", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        // playAndRecord + defaultToSpeaker: listen and talk without switching to the quiet earpiece
        try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try? s.setActive(true)
    }

    // MARK: - messages from the page

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let m = message.body as? [String: Any], let type = m["type"] as? String else { return }
        let id = m["id"] as? String ?? ""
        switch type {
        case "perm":
            requestPermissions { ok in self.send(["kind": "perm", "id": id, "ok": ok]) }
        case "listen":
            let lang = m["lang"] as? String ?? "en-US"
            let hints = m["hints"] as? [String] ?? []
            startListening(id: id, lang: lang, hints: hints, prompt: m["prompt"] as? String ?? "")
        case "stop":
            if id == recId && collecting { endOfSpeech(id) }
        case "abort":
            if id == recId { stopAudio(); recId = nil }
        case "speak":
            speak(id: id, text: m["text"] as? String ?? "", lang: m["lang"] as? String ?? "en-US",
                  rate: (m["rate"] as? Double) ?? 1.0)
        case "cancelSpeech":
            if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        default:
            break
        }
    }

    private func send(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            self.web.evaluateJavaScript("window.__native && window.__native.recv(\(json));", completionHandler: nil)
        }
    }

    // MARK: - permissions

    private func micAllowed() -> Bool {
        if #available(iOS 17.0, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    private func requestPermissions(_ done: @escaping (Bool) -> Void) {
        // The microphone is required. Apple's recognizer is only a second opinion, so it is optional.
        SFSpeechRecognizer.requestAuthorization { _ in
            let finish: (Bool) -> Void = { ok in DispatchQueue.main.async { done(ok) } }
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission { finish($0) }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { finish($0) }
            }
        }
    }

    // MARK: - listening

    private func recEvent(_ id: String, _ ev: String, _ extra: [String: Any] = [:]) {
        var o: [String: Any] = ["kind": "rec", "id": id, "ev": ev]
        for (k, v) in extra { o[k] = v }
        send(o)
    }

    private func fail(_ id: String, _ error: String) {
        stopAudio(); recId = nil
        recEvent(id, "error", ["error": error]); recEvent(id, "end")
    }

    private func startListening(id: String, lang: String, hints: [String], prompt: String) {
        stopAudio()
        recId = id
        self.lang = lang
        self.prompt = prompt
        guard micAllowed() else { fail(id, "not-allowed"); return }
        if !whisper.ready && SFSpeechRecognizer.authorizationStatus() != .authorized { fail(id, "network"); return }

        preRoll = []; samples = []; inSpeech = false; noise = 0; threshold = 0.02
        loudChunks = 0; quiet = 0; heardTime = 0; waitTime = 0
        appleAlts = []; appleFinal = false

        configureAudioSession()
        let input = audioEngine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            fail(id, "audio-capture"); return
        }
        converter = conv

        // Apple's recognizer listens to the same audio, in parallel
        if SFSpeechRecognizer.authorizationStatus() == .authorized,
           let rec = SFSpeechRecognizer(locale: Locale(identifier: lang)), rec.isAvailable {
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.contextualStrings = Array(hints.prefix(100))
            sfRecognizer = rec; sfRequest = req
            sfTask = rec.recognitionTask(with: req) { [weak self] result, _ in
                guard let r = result else { return }
                var alts: [String] = []
                for t in r.transcriptions where !alts.contains(t.formattedString) {
                    alts.append(t.formattedString); if alts.count >= 5 { break }
                }
                let final = r.isFinal
                DispatchQueue.main.async {
                    guard let self = self, self.recId == id else { return }
                    self.appleAlts = alts
                    if final { self.appleFinal = true }
                    if self.collecting, let first = alts.first { self.recEvent(id, "partial", ["alts": [first]]) }
                }
            }
        }

        let out = outFormat
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            guard let self = self else { return }
            self.sfRequest?.append(buffer)
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / inFormat.sampleRate + 64)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: out, frameCapacity: cap) else { return }
            var fed = false
            var err: NSError?
            conv.convert(to: pcm, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            guard err == nil, let ch = pcm.floatChannelData, pcm.frameLength > 0 else { return }
            let chunk = Array(UnsafeBufferPointer(start: ch[0], count: Int(pcm.frameLength)))
            DispatchQueue.main.async { self.onChunk(id, chunk) }
        }
        audioEngine.prepare()
        do { try audioEngine.start() } catch { fail(id, "audio-capture"); return }
        collecting = true
        recEvent(id, "start")
    }

    /// Simple voice-activity detection: wait for speech, then stop after ~0.7 s of quiet.
    private func onChunk(_ id: String, _ chunk: [Float]) {
        guard id == recId, collecting, !chunk.isEmpty else { return }
        var sum: Float = 0
        for x in chunk { sum += x * x }
        let rms = sqrt(sum / Float(chunk.count))
        let dur = Double(chunk.count) / 16000

        if !inSpeech {
            waitTime += dur
            preRoll.append(contentsOf: chunk)
            if preRoll.count > 8000 { preRoll.removeFirst(preRoll.count - 8000) }   // keep 0.5 s before speech
            noise = noise == 0 ? rms : noise * 0.95 + rms * 0.05
            threshold = max(0.015, noise * 2.8)
            loudChunks = rms > threshold ? loudChunks + 1 : 0
            if loudChunks >= 2 && waitTime > 0.15 {
                inSpeech = true
                samples = preRoll
                recEvent(id, "partial", ["alts": ["…"]])
            } else if waitTime > 20 {
                // nobody spoke: close quietly, the page reopens the mic
                stopAudio(); recId = nil; recEvent(id, "end")
            }
            return
        }
        samples.append(contentsOf: chunk)
        heardTime += dur
        quiet = rms < threshold * 0.8 ? quiet + dur : 0
        if quiet >= 0.7 || heardTime >= 8 { endOfSpeech(id) }
    }

    private func endOfSpeech(_ id: String) {
        guard collecting else { return }
        collecting = false
        let audio = samples
        stopCapture()
        sfRequest?.endAudio()

        let short = String(lang.prefix(2)).lowercased()
        let wlang = short == "fr" ? "fr" : "en"
        if whisper.ready && audio.count > 4000 {
            whisper.transcribe(audio, language: wlang, prompt: prompt) { [weak self] text in
                self?.collect(id, whisperText: text, wait: 0.5)
            }
        } else {
            collect(id, whisperText: "", wait: 1.5)
        }
    }

    /// Merge Whisper's answer with Apple's (waiting a little for Apple's final result).
    private func collect(_ id: String, whisperText: String, wait: Double) {
        guard id == recId else { return }
        let deadline = Date().addingTimeInterval(wait)
        func check() {
            guard id == self.recId else { return }
            if self.appleFinal || Date() >= deadline || self.sfTask == nil {
                var alts: [String] = []
                if !whisperText.isEmpty { alts.append(whisperText) }
                for a in self.appleAlts where !alts.contains(a) { alts.append(a) }
                self.stopAudio(); self.recId = nil
                if !alts.isEmpty { self.recEvent(id, "final", ["alts": Array(alts.prefix(6))]) }
                self.recEvent(id, "end")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { check() }
            }
        }
        check()
    }

    private func stopCapture() {
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func stopAudio() {
        collecting = false
        stopCapture()
        sfRequest?.endAudio()
        sfTask?.cancel()
        sfTask = nil
        sfRequest = nil
    }

    // MARK: - speech synthesis

    private func speak(id: String, text: String, lang: String, rate: Double) {
        if recId != nil { stopAudio(); recId = nil }
        configureAudioSession()
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: lang) ?? AVSpeechSynthesisVoice(language: String(lang.prefix(2)))
        let r = Float(rate) * AVSpeechUtteranceDefaultSpeechRate
        u.rate = min(max(r, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utteranceIds[ObjectIdentifier(u)] = id
        synth.speak(u)
    }

    private func utteranceDone(_ u: AVSpeechUtterance) {
        let key = ObjectIdentifier(u)
        guard let id = utteranceIds.removeValue(forKey: key) else { return }
        send(["kind": "tts", "id": id])
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.utteranceDone(u) }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.utteranceDone(u) }
    }
}
