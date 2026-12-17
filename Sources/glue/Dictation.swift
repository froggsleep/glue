import GlueCore
import AVFoundation
import Speech

/// Speech into the composer: the microphone feeds the system recognizer and the growing transcript
/// replaces what was dictated so far, so the person sees the words land as they speak.
@MainActor
final class Dictation: ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var transcript = ""
    @Published var error: String?

    private let recognizer: SFSpeechRecognizer?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    init(locale: Locale = .current) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    /// The system has a recognizer for the person's language (or English).
    var available: Bool { recognizer != nil }

    func toggle() { listening ? stop() : start() }

    func start() {
        error = nil
        guard let recognizer, recognizer.isAvailable else {
            error = "Speech recognition is not available right now"
            return
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                guard status == .authorized else {
                    self.error = "Allow glue under System Settings › Privacy & Security › Speech Recognition"
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    Task { @MainActor in
                        guard granted else {
                            self.error = "Allow glue under System Settings › Privacy & Security › Microphone"
                            return
                        }
                        self.listen(with: recognizer)
                    }
                }
            }
        }
    }

    private func listen(with recognizer: SFSpeechRecognizer) {
        guard !listening else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            error = "No microphone is available"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            self.error = "Could not start the microphone: \(error.localizedDescription)"
            return
        }
        self.request = request
        transcript = ""
        listening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result { self.transcript = result.bestTranscription.formattedString }
                // Ending the audio delivers the last result and then an error or `isFinal`; both end the task.
                if result?.isFinal == true || error != nil {
                    if let error, self.listening, self.transcript.isEmpty { self.error = Self.describe(error) }
                    self.stopEngine()
                    self.task = nil
                    self.request = nil
                }
            }
        }
    }

    /// Stops listening; the recognizer still delivers the final words it heard.
    func stop() {
        guard listening else { return }
        stopEngine()
        request?.endAudio()
    }

    private func stopEngine() {
        guard listening else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        listening = false
    }

    private static func describe(_ error: Error) -> String? {
        let nsError = error as NSError
        // No words in the audio, or the task was cancelled: nothing to tell the person.
        if nsError.domain == "kAFAssistantErrorDomain", [1110, 216, 203].contains(nsError.code) { return nil }
        return error.localizedDescription
    }
}
