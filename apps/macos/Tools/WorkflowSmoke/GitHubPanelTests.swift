@testable import Talos
import SwiftUI

extension WindowProbe {
    func gitHubWorkflows() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PullRequestFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let previous = model.settings.githubAPIBase
        defer { model.settings.githubAPIBase = previous }
        let root = model.projectURL
        let repo = GitHubRepository(owner: "fixture", name: "project", host: "github.example.invalid")
        let base = "https://" + repo.host
        model.settings.githubAPIBase = base
        var branch = "first-change"
        var failPush = true
        var authenticated = true
        var waiting = false
        let actions = GitHubPanel.Actions(
            checkout: { _ in (repo, branch) },
            connect: { host, endpoint in
                guard host == repo.host, authenticated, endpoint != base + "/offline" else { return nil }
                if endpoint == base + "/slow" {
                    waiting = true
                    try? await Task.sleep(for: .seconds(10))
                    waiting = false
                }
                return GitHubService(apiBase: endpoint, token: "fixture", session: session)
            },
            push: { url, ref in
                guard url == root, ref == "first-change" else { return .failure(GitHubError.message("Wrong checkout")) }
                if failPush { return .failure(GitHubError.message("Fixture push refused")) }
                return .success("")
            }
        )
        try await show(GitHubPanel(initialPath: "Fixture.swift", actions: actions))
        _ = try await expect("Connected")
        _ = try await expect("first change")
        try await press("Push Branch")
        _ = try await expect("Fixture push refused")
        failPush = false
        try await press("Push Branch")
        _ = try await expect("Pushed first-change.")
        try await press("Create Pull Request")
        _ = try await expect("Created pull request #8.")
        _ = try await expect("Open in Browser", role: "AXButton", enabled: true)
        try await expectDisabled("Submit Review")
        try await expectDisabled("Add Review Comment")
        try await setReviewText("Inline note", at: 0)
        try await press("Add Review Comment")
        _ = try await expect("https://github.example.invalid/comment/1")
        try await expectDisabled("Add Review Comment")
        try await setReviewText("Second note", at: 0)
        try await setReviewText("Review summary fixture", at: 1)
        try await press("Submit Review")
        _ = try await expect("https://github.example.invalid/review/1")
        try await expectDisabled("Submit Review")

        // Reusing the sheet after a branch change must never prefill a previous
        // branch's title, file comment, or review decision.
        try await setReviewText("For the previous pull request only", at: 1)
        authenticated = false
        try await press("Refresh")
        _ = try await expect("For the previous pull request only")
        try await expectDisabled("Submit Review")
        authenticated = true
        branch = "other-change"
        try await press("Refresh")
        _ = try await expect("other change")
        model.settings.githubAPIBase = base + "/open"
        try await settle()
        try await press("Refresh")
        _ = try await expect("Open pull request", role: "AXHeading")
        try await expectDisabled("Submit Review")
        try await expectDisabled("Open in Browser")

        model.settings.githubAPIBase = base + "/offline"
        try await settle()
        try await press("Refresh")
        _ = try await expect("Not available")
        try await expectDisabled("Create Pull Request")
        model.settings.githubAPIBase = base + "/denied"
        try await settle()
        try await press("Refresh")
        _ = try await expect("Fixture authentication failed")
        _ = try await expect("Connection unverified")
        try await expectDisabled("Create Pull Request")

        model.settings.githubAPIBase = base + "/slow"
        try await settle()
        try await press("Refresh")
        try await wait("pending authentication") { waiting }
        model.settings.githubAPIBase = base + "/open"
        try await wait("cancelled authentication") { !waiting }
        try await expectDisabled("Create Pull Request")
        try await press("Refresh")
        _ = try await expect("Connected")
        _ = try await expect("Open pull request", role: "AXHeading")
        try await show(EmptyView())
        print("PASS isolated GitHub authentication, branch push, pull request, comment, review and endpoint changes")
    }

    private func expectDisabled(_ label: String) async throws {
        let button = try await expect(label, role: "AXButton")
        guard !button.enabled else { throw Failure("Unexpectedly enabled \(label)") }
    }

    private func setReviewText(_ text: String, at index: Int) async throws {
        let fields = controls().filter { $0.role == "AXTextArea" }
        guard fields.count == 2 else { throw Failure("Expected two review editors, found \(fields.count)") }
        let field = fields[index].element
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success else {
            throw Failure("Could not update review editor \(index)")
        }
        try await settle()
    }
}

/// Intercept all requests on this session, including unrecognized URLs. Responses
/// for successful writes depend on the actual JSON sent by the native controls.
private final class PullRequestFixture: URLProtocol {
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "github.example.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data: String
        var status = 200
        let pull = #"{"number":8,"title":"First change","head":{"ref":"first-change","sha":"head-8"},"base":{"ref":"trunk"},"html_url":"https://github.example.invalid/fixture/project/pull/8"}"#
        switch (request.httpMethod, url.path) {
        case ("GET", "/repos/fixture/project"), ("GET", "/open/repos/fixture/project"):
            data = #"{"default_branch":"trunk"}"#
        case ("GET", "/repos/fixture/project/pulls"):
            data = "[]"
        case ("GET", "/open/repos/fixture/project/pulls"):
            data = #"[{"number":9,"title":"Other change","draft":true,"head":{"ref":"other-change","sha":"head-9"},"html_url":"https://different.invalid/pull/9"}]"#
        case ("GET", let path) where path.hasPrefix("/denied/"):
            status = 403
            data = #"{"message":"Fixture authentication failed"}"#
        case ("POST", "/repos/fixture/project/pulls"):
            let payload = body()
            data = payload["head"] as? String == "first-change" && payload["title"] as? String == "first change"
                && payload["base"] as? String == "trunk" ? pull : "{}"
        case ("POST", "/repos/fixture/project/pulls/8/comments"):
            let payload = body()
            data = payload["body"] as? String == "Inline note" && payload["commit_id"] as? String == "head-8"
                && payload["path"] as? String == "Fixture.swift" && payload["line"] as? Int == 1
                ? #"{"html_url":"https://github.example.invalid/comment/1"}"# : "{}"
        case ("POST", "/repos/fixture/project/pulls/8/reviews"):
            let payload = body()
            let comments = payload["comments"] as? [[String: Any]]
            data = payload["body"] as? String == "Review summary fixture" && payload["event"] as? String == "COMMENT"
                && payload["commit_id"] as? String == "head-8" && comments?.count == 1
                && comments?.first?["body"] as? String == "Second note"
                ? #"{"html_url":"https://github.example.invalid/review/1"}"# : "{}"
        default:
            status = 404
            data = #"{"message":"Unrecognized fixture request"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> [String: Any] {
        if let data = request.httpBody { return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }
        guard let stream = request.httpBodyStream else { return [:] }
        stream.open()
        defer { stream.close() }
        return (try? JSONSerialization.jsonObject(with: stream) as? [String: Any]) ?? [:]
    }
}
