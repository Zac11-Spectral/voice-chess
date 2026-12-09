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

    // speech in
    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recId: String?
    private var lastAlts: [String] = []
    private var silenceTimer: Timer?
    private var capTimer: Timer?
    private var finalTimer: Timer?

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
            startListening(id: id, lang: lang, hints: hints)
        case "stop":
            if id == recId { request?.endAudio(); armFinalFallback(id) }
        case "abort":
            if id == recId { teardownRecognition(); recId = nil }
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

    private func requestPermissions(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            let speechOK = status == .authorized
            let finish: (Bool) -> Void = { micOK in
                DispatchQueue.main.async { done(speechOK && micOK) }
            }
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission { finish($0) }
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission { finish($0) }
            }
        }
    }

    // MARK: - speech recognition

    private func recEvent(_ id: String, _ ev: String, _ extra: [String: Any] = [:]) {
        var o: [String: Any] = ["kind": "rec", "id": id, "ev": ev]
        for (k, v) in extra { o[k] = v }
        send(o)
    }

    private func startListening(id: String, lang: String, hints: [String]) {
        teardownRecognition()
        recId = id
        lastAlts = []

        if SFSpeechRecognizer.authorizationStatus() != .authorized {
            recEvent(id, "error", ["error": "not-allowed"]); recEvent(id, "end"); recId = nil; return
        }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: lang)) ?? SFSpeechRecognizer(),
              rec.isAvailable else {
            recEvent(id, "error", ["error": "network"]); recEvent(id, "end"); recId = nil; return
        }
        recognizer = rec

        configureAudioSession()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = Array(hints.prefix(100))
        request = req

        let input = audioEngine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else {
            recEvent(id, "error", ["error": "audio-capture"]); recEvent(id, "end"); recId = nil; return
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak req] buffer, _ in
            req?.append(buffer)
        }
        audioEngine.prepare()
        do { try audioEngine.start() } catch {
            input.removeTap(onBus: 0)
            recEvent(id, "error", ["error": "audio-capture"]); recEvent(id, "end"); recId = nil; return
        }
        recEvent(id, "start")

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async { self?.handle(id: id, result: result, error: error) }
        }
        // hard cap so a silent room doesn't keep one session open forever
        capTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: false) { [weak self] _ in
            guard let self = self, self.recId == id else { return }
            self.request?.endAudio(); self.armFinalFallback(id)
        }
    }

    private func handle(id: String, result: SFSpeechRecognitionResult?, error: Error?) {
        guard id == recId else { return }
        if let r = result {
            var alts: [String] = []
            for t in r.transcriptions where !alts.contains(t.formattedString) {
                alts.append(t.formattedString)
                if alts.count >= 6 { break }
            }
            if r.isFinal { finish(id, alts); return }
            lastAlts = alts
            if let first = alts.first { recEvent(id, "partial", ["alts": [first]]) }
            // the move is over once you've been quiet for a moment
            silenceTimer?.invalidate()
            silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
                guard let self = self, self.recId == id else { return }
                self.request?.endAudio(); self.armFinalFallback(id)
            }
        }
        if error != nil { finish(id, lastAlts) }
    }

    /// If Apple's final result never arrives, use the last partial result.
    private func armFinalFallback(_ id: String) {
        finalTimer?.invalidate()
        finalTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            guard let self = self, self.recId == id else { return }
            self.finish(id, self.lastAlts)
        }
    }

    private func finish(_ id: String, _ alts: [String]) {
        guard id == recId else { return }
        teardownRecognition()
        recId = nil
        if !alts.isEmpty { recEvent(id, "final", ["alts": alts]) }
        recEvent(id, "end")
    }

    private func teardownRecognition() {
        silenceTimer?.invalidate(); silenceTimer = nil
        capTimer?.invalidate(); capTimer = nil
        finalTimer?.invalidate(); finalTimer = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
    }

    // MARK: - speech synthesis

    private func speak(id: String, text: String, lang: String, rate: Double) {
        if recId != nil { teardownRecognition(); recId = nil }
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
