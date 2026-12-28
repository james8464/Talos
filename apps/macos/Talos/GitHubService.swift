import Foundation

struct GitHubRepository: Sendable {
    let owner: String
    let name: String
    var host = "github.com"

    var fullName: String { "\(owner)/\(name)" }

    func apiEndpoint(configured: String) throws -> String {
        let publicAPI = "https://api.github.com"
        let endpoint = host != "github.com" && configured == publicAPI ? "https://\(host)/api/v3" : configured
        guard let components = URLComponents(string: endpoint),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == (host == "github.com" ? "api.github.com" : host),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else {
            throw GitHubError.message(String(localized: "The GitHub API address must match the repository host and use HTTPS."))
        }
        return url.absoluteString
    }
}

struct GitHubPullRequest: Identifiable, Sendable {
    let id: Int
    let number: Int
    let title: String
    let htmlURL: String
    let state: String
    let head: String
    let headSHA: String?
    let base: String
    let draft: Bool
}

struct GitHubReviewCommentInput: Sendable {
    let path: String
    let line: Int
    let body: String
}

enum GitHubError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

struct GitHubService: Sendable {
    private static let apiSession = URLSession(configuration: .ephemeral, delegate: GitHubRedirectGuard(), delegateQueue: nil)

    let apiBase: URL
    let token: String
    let session: URLSession

    init(apiBase: String, token: String, session: URLSession? = nil) {
        self.token = token
        self.session = session ?? Self.apiSession
        self.apiBase = URL(string: apiBase) ?? URL(string: "https://api.github.com")!
    }

    static func resolveToken(for host: String) async -> String? {
        await Task.detached(priority: .userInitiated) { readToken(for: host) }.value
    }

    private static func readToken(for host: String) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let keys = host == "github.com" ? ["GH_TOKEN", "GITHUB_TOKEN"]
            : environment["GH_HOST"]?.lowercased() == host ? ["GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"] : []
        for key in keys {
            if let value = environment[key], !value.isEmpty { return value }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/gh").path,
            "/opt/homebrew/bin/gh",
            "/usr/local/bin/gh",
            "/usr/bin/gh",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            if let token = runToken(executable: path, host: host) { return token }
        }
        return nil
    }

    private static func runToken(executable: String, host: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["auth", "token", "--hostname", host]
        var environment = ProcessInfo.processInfo.environment
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"] {
            environment.removeValue(forKey: key)
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    static func repository(in root: URL) async -> GitHubRepository? {
        guard let remote = await GitService.originRemote(in: root) else { return nil }
        return parseRemote(remote)
    }

    static func parseRemote(_ remote: String) -> GitHubRepository? {
        let value = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        func isGitHub(_ host: String) -> Bool {
            let host = host.lowercased()
            return host == "github.com" || host.hasPrefix("github.") || host.hasSuffix(".github.com")
        }
        if value.hasPrefix("git@") {
            let parts = value.dropFirst(4).split(separator: ":", maxSplits: 1)
            guard parts.count == 2, isGitHub(String(parts[0])) else { return nil }
            return repoPath(String(parts[1]), host: String(parts[0]))
        }
        guard let url = URL(string: value), let host = url.host, isGitHub(host) else { return nil }
        return repoPath(url.path, host: host)
    }

    private static func repoPath(_ raw: String, host: String) -> GitHubRepository? {
        var path = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts.allSatisfy({
            $0 != "." && $0 != ".." && $0.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil
        }) else { return nil }
        let host = host.lowercased()
        return GitHubRepository(owner: String(parts[0]), name: String(parts[1]),
                                host: host == "ssh.github.com" ? "github.com" : host)
    }

    static func push(in root: URL, branch: String) async -> Result<String, Error> {
        guard !Task.isCancelled else { return .failure(CancellationError()) }
        guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.hasPrefix("+"),
              !branch.contains(":"), !branch.contains("*"), !branch.contains("\0"),
              let current = await GitService.currentBranch(in: root),
              current.utf8.elementsEqual(branch.utf8) else {
            return .failure(GitHubError.message("The selected branch is no longer checked out. Refresh before pushing."))
        }
        let ref = "refs/heads/" + branch
        // Repository preferences can implicitly publish other references.
        let result = await ToolRunner.runProcessDirect(
            "/usr/bin/git", ["push", "--set-upstream", "--no-follow-tags", "--recurse-submodules=no",
                             "--", "origin", "\(ref):\(ref)"],
            directory: root, timeout: 120, environment: ["GIT_TERMINAL_PROMPT": "0"]
        )
        if result.timedOut {
            return .failure(GitHubError.message(String(localized: "The Git push timed out. Refresh the remote branch before retrying.")))
        }
        guard result.code == 0 else {
            return .failure(GitHubError.message(result.text.isEmpty ? "git push failed." : result.text))
        }
        return .success(result.text)
    }

    func defaultBranch(repository: GitHubRepository) async throws -> String {
        let response = try await request(
            "GET",
            path: "/repos/\(repository.owner)/\(repository.name)"
        )
        guard let branch = response["default_branch"] as? String, !branch.isEmpty else {
            throw GitHubError.message("GitHub returned no default branch.")
        }
        return branch
    }

    func openPullRequests(repository: GitHubRepository, branch: String) async throws -> [GitHubPullRequest] {
        let response = try await requestAny(
            "GET",
            path: "/repos/\(repository.owner)/\(repository.name)/pulls",
            query: [
                "state": "open",
                "head": "\(repository.owner):\(branch)",
            ]
        )
        guard let rows = response as? [[String: Any]] else {
            throw GitHubError.message("GitHub returned an unreadable response.")
        }
        return rows.compactMap(parsePullRequest)
    }

    func pullRequestState(repository: GitHubRepository, branch: String) async throws -> (base: String, open: GitHubPullRequest?) {
        async let base = defaultBranch(repository: repository)
        if branch.isEmpty { return (try await base, nil) }
        async let open = openPullRequests(repository: repository, branch: branch)
        return try await (base, open.first)
    }

    func createPullRequest(
        repository: GitHubRepository,
        title: String,
        body: String,
        head: String,
        base: String,
        draft: Bool
    ) async throws -> GitHubPullRequest {
        let response = try await request(
            "POST",
            path: "/repos/\(repository.owner)/\(repository.name)/pulls",
            body: [
                "title": title,
                "body": body,
                "head": head,
                "base": base,
                "draft": draft,
            ]
        )
        guard let pr = parsePullRequest(response) else {
            throw GitHubError.message("GitHub returned an unreadable pull request.")
        }
        return pr
    }

    func addReviewComment(
        repository: GitHubRepository,
        number: Int,
        commitID: String,
        comment: GitHubReviewCommentInput
    ) async throws -> String {
        let response = try await request(
            "POST",
            path: "/repos/\(repository.owner)/\(repository.name)/pulls/\(number)/comments",
            body: [
                "body": comment.body,
                "commit_id": commitID,
                "path": comment.path,
                "line": comment.line,
                "side": "RIGHT",
            ]
        )
        return response["html_url"] as? String ?? "Review comment added."
    }

    func submitReview(
        repository: GitHubRepository,
        number: Int,
        event: String,
        body: String,
        comments: [GitHubReviewCommentInput],
        commitID: String
    ) async throws -> String {
        let payloadComments = comments.map { comment in
            [
                "path": comment.path,
                "line": comment.line,
                "side": "RIGHT",
                "body": comment.body,
            ] as [String: Any]
        }
        let response = try await request(
            "POST",
            path: "/repos/\(repository.owner)/\(repository.name)/pulls/\(number)/reviews",
            body: [
                "commit_id": commitID,
                "event": event,
                "body": body,
                "comments": payloadComments,
            ]
        )
        return response["html_url"] as? String ?? "Review submitted."
    }

    private func request(
        _ method: String,
        path: String,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        let any = try await requestAny(method, path: path, query: [:], body: body)
        guard let object = any as? [String: Any] else {
            throw GitHubError.message("GitHub returned an unreadable response.")
        }
        return object
    }

    private func requestAny(
        _ method: String,
        path: String,
        query: [String: String] = [:],
        body: [String: Any]? = nil
    ) async throws -> Any {
        var components = URLComponents(url: apiBase, resolvingAgainstBaseURL: false)
        let basePath = components?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        components?.path = "/" + [basePath, path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))]
            .filter { !$0.isEmpty }.joined(separator: "/")
        if !query.isEmpty {
            components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components?.url else {
            throw GitHubError.message("The GitHub API URL is invalid.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Talos", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GitHubError.message("GitHub returned no response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            throw GitHubError.message(Self.describe(error: object, status: http.statusCode))
        }
        do {
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            throw GitHubError.message("GitHub returned an unreadable response.")
        }
    }

    static func describe(error object: [String: Any], status: Int) -> String {
        let base = object["message"] as? String ?? "GitHub answered \(status)."
        let details = (object["errors"] as? [[String: Any]] ?? []).compactMap { row -> String? in
            if let message = row["message"] as? String { return message }
            if let code = row["code"] as? String { return code }
            return nil
        }
        guard !details.isEmpty else { return base }
        return base + ": " + details.joined(separator: "; ")
    }

    private func parsePullRequest(_ row: [String: Any]) -> GitHubPullRequest? {
        guard let number = row["number"] as? Int else { return nil }
        return GitHubPullRequest(
            id: number,
            number: number,
            title: row["title"] as? String ?? "Pull request",
            htmlURL: row["html_url"] as? String ?? "",
            state: row["state"] as? String ?? "open",
            head: ((row["head"] as? [String: Any])?["ref"] as? String) ?? "",
            headSHA: (row["head"] as? [String: Any])?["sha"] as? String,
            base: ((row["base"] as? [String: Any])?["ref"] as? String) ?? "",
            draft: row["draft"] as? Bool ?? false
        )
    }

}

private final class GitHubRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin = task.originalRequest?.url, let target = request.url,
              target.scheme?.lowercased() == "https", origin.host?.lowercased() == target.host?.lowercased(),
              (origin.port ?? 443) == (target.port ?? 443), target.user == nil, target.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
