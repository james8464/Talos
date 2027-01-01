import Foundation
import AppKit
import AVFoundation
import Speech

@MainActor
final class DictationController: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    @Published private(set) var speechStatus = SFSpeechRecognizer.authorizationStatus()
    @Published private(set) var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var error: String?

    var onTranscript: ((String) -> Void)?

    typealias Update = @MainActor (String?, Bool, Error?) -> Void
    typealias StopCapture = @MainActor (_ cancel: Bool) -> Void
    typealias Capture = @MainActor (@escaping Update) throws -> StopCapture
    private let capture: Capture
    private var stopCapture: StopCapture?
    private var recordingID: UUID?

    private let authorizeSpeech: @MainActor () async -> SFSpeechRecognizerAuthorizationStatus
    private let authorizeMicrophone: @MainActor () async -> AVAuthorizationStatus

    init(
        authorizeSpeech: @escaping @MainActor () async -> SFSpeechRecognizerAuthorizationStatus = {
            await DictationController.requestSpeechAuthorizationIfNeeded()
        },
        authorizeMicrophone: @escaping @MainActor () async -> AVAuthorizationStatus = {
            await DictationController.requestMicrophoneAuthorizationIfNeeded()
        },
        capture: Capture? = nil
    ) {
        self.capture = capture ?? { try DictationController.startMicrophone($0) }
        self.authorizeSpeech = authorizeSpeech
        self.authorizeMicrophone = authorizeMicrophone
    }

    func start() {
        guard recordingID == nil else { return }
        let id = UUID()
        recordingID = id
        Task { await startRecording(id: id) }
    }

    func stop() {
        finishRecording(keepTranscript: true)
    }

    func cancel() {
        finishRecording(keepTranscript: false, cancel: true)
    }

    private func startRecording(id: UUID) async {
        guard recordingID == id else { return }
        defer { if recordingID == id && !isRecording { recordingID = nil } }
        error = nil
        guard await ensurePermissions(id: id), recordingID == id else { return }
        transcript = ""
        do {
            let stop = try capture { [weak self] text, final, error in
                guard let self, self.recordingID == id else { return }
                if let text {
                    self.transcript = text
                    self.onTranscript?(text)
                    // A subscriber can switch chats or restart during publication.
                    guard self.recordingID == id else { return }
                }
                if final {
                    self.finishRecording(keepTranscript: true)
                } else if let error {
                    if ![216, 203].contains((error as NSError).code) {
                        self.error = "Dictation stopped: \(error.localizedDescription)"
                    }
                    self.finishRecording(keepTranscript: !self.transcript.isEmpty)
                }
            }
            guard recordingID == id else { stop(true); return }
            stopCapture = stop
            isRecording = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func startMicrophone(_ update: @escaping Update) throws -> StopCapture {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable else {
            throw ToolError.message("Speech recognition is not available right now.")
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw ToolError.message("No microphone input is available.")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw ToolError.message("Could not start the microphone: \(error.localizedDescription)")
        }

        let task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in update(text, final, error) }
        }
        return { cancel in
            engine.stop()
            input.removeTap(onBus: 0)
            request.endAudio()
            if cancel { task.cancel() } else { task.finish() }
        }
    }

    private func finishRecording(keepTranscript: Bool, cancel: Bool = false) {
        recordingID = nil
        let stop = stopCapture
        stopCapture = nil
        isRecording = false
        if !keepTranscript { transcript = "" }
        stop?(cancel)
    }

    private func ensurePermissions(id: UUID) async -> Bool {
        let speech = await authorizeSpeech()
        guard recordingID == id else { return false }
        speechStatus = speech
        guard speech == .authorized else {
            error = "Speech recognition permission is required. Enable Talos in System Settings → Privacy & Security → Speech Recognition."
            return false
        }

        let microphone = await authorizeMicrophone()
        guard recordingID == id else { return false }
        microphoneStatus = microphone
        guard microphone == .authorized else {
            error = "Microphone permission is required. Enable Talos in System Settings → Privacy & Security → Microphone."
            return false
        }
        return true
    }

    static func requestPermissions() async -> (speech: SFSpeechRecognizerAuthorizationStatus, microphone: AVAuthorizationStatus) {
        let speech = await requestSpeechAuthorizationIfNeeded()
        guard speech == .authorized else {
            return (speech, AVCaptureDevice.authorizationStatus(for: .audio))
        }
        return (speech, await requestMicrophoneAuthorizationIfNeeded())
    }

    private static func requestMicrophoneAuthorizationIfNeeded() async -> AVAuthorizationStatus {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        guard current == .notDetermined else { return current }
        return await AVCaptureDevice.requestAccess(for: .audio) ? .authorized : .denied
    }

    static func currentPermissions() -> (speech: SFSpeechRecognizerAuthorizationStatus, microphone: AVAuthorizationStatus) {
        (SFSpeechRecognizer.authorizationStatus(), AVCaptureDevice.authorizationStatus(for: .audio))
    }

    private static func requestSpeechAuthorizationIfNeeded() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            let resume: (SFSpeechRecognizerAuthorizationStatus) -> Void = { status in
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                lock.unlock()
                continuation.resume(returning: status)
            }
            SFSpeechRecognizer.requestAuthorization { status in
                resume(status)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                resume(.denied)
            }
        }
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openSpeechSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Transcribes an audio file with the same on-device settings used for live dictation.
    static func transcribeFile(_ url: URL) async throws -> String {
        try Task.checkCancellation()
        let speech = await requestSpeechAuthorizationIfNeeded()
        try Task.checkCancellation()
        guard speech == .authorized else {
            throw NSError(
                domain: "TalosDictation",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognition permission is not authorized."]
            )
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current),
              recognizer.isAvailable else {
            throw NSError(
                domain: "TalosDictation",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognition is unavailable."]
            )
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        return try await recognize { finish in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    finish(.success(result.bestTranscription.formattedString))
                } else if let error {
                    finish(.failure(error))
                }
            }
            return { task.cancel() }
        }
    }

    /// Serialize the recognition callback, caller cancellation and timeout.
    /// Release the audio task immediately, even if no callback ever arrives.
    @MainActor
    private final class Pending {
        var continuation: CheckedContinuation<String, Error>?
        var cancel: (() -> Void)?
        var timer: Task<Void, Never>?

        func finish(_ result: Result<String, Error>, abort: Bool = false) {
            guard let continuation else { return }
            self.continuation = nil
            timer?.cancel()
            timer = nil
            if abort { cancel?() }
            cancel = nil
            continuation.resume(with: result)
        }
    }

    static func recognize(timeout: Duration = .seconds(60),
                          start: (@escaping @Sendable (Result<String, Error>) -> Void) -> () -> Void) async throws -> String {
        let pending = Pending()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending.continuation = continuation
                pending.cancel = start { result in
                    Task { @MainActor in pending.finish(result) }
                }
                pending.timer = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    pending.finish(.failure(NSError(domain: "TalosDictation", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: "Transcription timed out."
                    ])), abort: true)
                }
            }
        } onCancel: {
            Task { @MainActor in pending.finish(.failure(CancellationError()), abort: true) }
        }
    }
}
