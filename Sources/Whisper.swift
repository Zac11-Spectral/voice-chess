import Foundation
import whisper

/// On-device speech recognition with OpenAI's Whisper model (whisper.cpp, Metal GPU).
/// Nothing leaves the phone. One transcription at a time, on its own queue.
final class WhisperEngine {
    private var ctx: OpaquePointer?
    private let queue = DispatchQueue(label: "voicechess.whisper", qos: .userInitiated)
    private(set) var ready = false

    func load(path: String, done: @escaping (Bool) -> Void) {
        queue.async {
            var p = whisper_context_default_params()
            #if targetEnvironment(simulator)
            p.use_gpu = false
            #else
            p.use_gpu = true
            p.flash_attn = true
            #endif
            let c = whisper_init_from_file_with_params(path, p)
            self.ctx = c
            DispatchQueue.main.async {
                self.ready = c != nil
                done(c != nil)
            }
        }
    }

    /// samples: 16 kHz mono float. Calls back on the main thread with the text ("" on failure).
    func transcribe(_ samples: [Float], language: String, prompt: String, done: @escaping (String) -> Void) {
        queue.async {
            guard let ctx = self.ctx, !samples.isEmpty else {
                DispatchQueue.main.async { done("") }
                return
            }
            var audio = samples
            // Whisper wants at least ~1 s of audio: pad short words with a little silence
            if audio.count < 17600 { audio += [Float](repeating: 0, count: 17600 - audio.count) }

            var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
            params.beam_search.beam_size = 5
            params.n_threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
            params.print_progress = false
            params.print_realtime = false
            params.print_timestamps = false
            params.print_special = false
            params.translate = false
            params.no_context = true
            params.no_timestamps = true
            params.single_segment = true
            params.suppress_blank = true

            var text = ""
            language.withCString { lang in
                prompt.withCString { pr in
                    params.language = lang
                    params.initial_prompt = pr
                    audio.withUnsafeBufferPointer { buf in
                        if whisper_full(ctx, params, buf.baseAddress, Int32(buf.count)) == 0 {
                            for i in 0..<whisper_full_n_segments(ctx) {
                                if let s = whisper_full_get_segment_text(ctx, i) { text += String(cString: s) }
                            }
                        }
                    }
                }
            }
            let cleaned = WhisperEngine.clean(text)
            DispatchQueue.main.async { done(cleaned) }
        }
    }

    /// Drop non-speech tags such as [BLANK_AUDIO], (music), ♪
    static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\\[[^\\]]*\\]|\\([^)]*\\)|♪", with: " ", options: .regularExpression)
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}
