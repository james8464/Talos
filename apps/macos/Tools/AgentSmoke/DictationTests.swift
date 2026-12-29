@testable import Talos
import Foundation

@MainActor
func checkDictationPermissions(home: URL) async throws {
    var speechRequests = 0
    var microphoneRequests = 0
    let controller = DictationController(authorizeSpeech: {
        speechRequests += 1
        return speechRequests == 1 ? .denied : .authorized
    }, authorizeMicrophone: {
        microphoneRequests += 1
        return .denied
    })
    func waitForPermissionFailure(_ message: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while controller.error?.hasPrefix(message) != true {
            guard ContinuousClock.now < deadline else {
                throw AgentSmoke.Failure("Missing dictation error for \(message)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    controller.start()
    controller.cancel()
    controller.start()
    controller.start()
    try await waitForPermissionFailure("Speech recognition")
    guard speechRequests == 1, microphoneRequests == 0, !controller.isRecording,
          controller.speechStatus == .denied else {
        throw AgentSmoke.Failure("Stale or duplicate request survived speech denial")
    }
    controller.start()
    try await waitForPermissionFailure("Microphone")
    guard speechRequests == 2, microphoneRequests == 1, !controller.isRecording,
          controller.microphoneStatus == .denied, controller.speechStatus == .authorized else {
        throw AgentSmoke.Failure("Microphone denial was lost")
    }
    controller.start()
    controller.stop()
    await Task.yield()
    guard speechRequests == 2, controller.transcript.isEmpty else {
        throw AgentSmoke.Failure("Stopped dictation requested permissions or changed the transcript")
    }

    // The MainActor cannot run this child before cancellation.
    let cancelled = Task { @MainActor in
        try await DictationController.transcribeFile(home.appendingPathComponent("missing.wav"))
    }
    cancelled.cancel()
    do {
        _ = try await cancelled.value
        throw AgentSmoke.Failure("Cancelled transcription completed")
    } catch is CancellationError {}
    print("PASS dictation denials, retry and cancellation without recording")
}
