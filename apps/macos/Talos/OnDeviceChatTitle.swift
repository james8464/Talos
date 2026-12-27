import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum OnDeviceChatTitle {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    static func generate(prompt: String, instructions: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt,
                    options: GenerationOptions(maximumResponseTokens: 40))
                try Task.checkCancellation()
                return ChatTitle.generated(response.content)
            } catch { return nil }
        }
        #endif
        return nil
    }
}
