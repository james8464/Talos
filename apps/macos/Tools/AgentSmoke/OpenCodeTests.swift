@testable import Talos
import Foundation

/// Exercise the real request builder and decoder without sending the request.
@MainActor
func checkOpenCodeCatalog() async throws {
    let request = try OpenCodeCatalog.makeRequest(token: "fixture")
    guard let url = request.url, url.absoluteString == "https://opencode.ai/inference/go/v1/models",
          request.httpMethod == "GET", request.httpBody == nil,
          request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
          request.value(forHTTPHeaderField: "Accept") == "application/json",
          request.value(forHTTPHeaderField: "Origin") == "https://opencode.ai",
          request.value(forHTTPHeaderField: "Referer") == "https://opencode.ai/" else {
        throw AgentSmoke.Failure("Unexpected OpenCode catalog request")
    }

    func decode(_ status: Int, _ body: String) throws -> [OpenCodeModel] {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            throw AgentSmoke.Failure("Invalid catalog test response")
        }
        return try OpenCodeCatalog.decode(Data(body.utf8), response: response)
    }

    let models = try decode(200, #"""
    {"data":[
      {"id":"chat","name":"Vision","type":"chat","recommended_api":"chat-completions",
       "modalities":{"input":["text","image/png"]},"capabilities":{"reasoning":{"effort":["low","high"]}},
       "limit":{"context":128000},"api":{"chat-completions":{"base_url":"https://opencode.ai/chat/"}}},
      {"id":"answer","type":"chat","recommended_api":"responses",
       "api":{"responses":{"base_url":"https://opencode.ai/answer"}}},
      {"id":"message","type":"chat","recommended_api":"messages",
       "api":{"messages":{"base_url":"https://opencode.ai/message"}}},
      {"id":"external","type":"chat","recommended_api":"chat-completions",
       "api":{"chat-completions":{"base_url":"https://other.invalid/chat"}}},
      {"id":"unknown","type":"chat","recommended_api":"other"},
      {"id":"embedding","type":"embedding"},{"type":"chat"},{"type":"chat","id":"  "}
    ]}
    """#)
    guard models.map(\.id) == ["chat", "answer", "message", "external", "unknown"],
          models.filter(\.isRouted).map(\.id) == ["chat", "answer", "message"],
          models.filter(\.supportsChatCompletions).map(\.id) == ["chat"],
          models.filter(\.supportsVision).map(\.id) == ["chat"],
          models[0].name == "Vision", models[0].reasoningEfforts == ["low", "high"],
          models[0].contextLimit == 128000, models[0].chatBaseURL == "https://opencode.ai/chat",
          models[1].name == "answer", models[1].responsesBaseURL == "https://opencode.ai/answer",
          models[1].contextLimit == nil, models[1].reasoningEfforts.isEmpty,
          models[2].messagesBaseURL == "https://opencode.ai/message", models[3].chatBaseURL == nil else {
        throw AgentSmoke.Failure("OpenCode model filtering, metadata or routing changed")
    }

    let unreadable = OpenCodeAuthError.message("OpenCode Go returned an unreadable model list.")
    let failures: [(Int, String, OpenCodeAuthError)] = [
        (401, "private", .rejectedKey),
        (503, "private", .message("OpenCode Go model discovery failed.")),
        (200, "{", unreadable),
        (200, #"{"data":{}}"#, unreadable)
    ]
    for (status, body, expected) in failures {
        do {
            _ = try decode(status, body)
            throw AgentSmoke.Failure("OpenCode accepted an invalid catalog response")
        } catch let error as OpenCodeAuthError where error == expected {
            continue
        }
    }
    print("PASS OpenCode catalog request, model capabilities, routes and failure handling")
}
