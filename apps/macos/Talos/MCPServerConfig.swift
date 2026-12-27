import Foundation

struct MCPServerConfig: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var command: String = ""
    var args: [String] = []
    var env: [String: String] = [:]
    var url: String? = nil
    var enabled = true
}

enum CodexMCPImport {
    struct Preview: Sendable {
        let servers: [MCPServerConfig]
        let skipped: [String]
    }

    static func preview(_ data: Data, existingNames: Set<String>) throws -> Preview {
        let entries = try JSONDecoder().decode([Entry].self, from: data)
        var names = existingNames
        var servers: [MCPServerConfig] = []
        var skipped: [String] = []
        for entry in entries {
            guard !entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !names.contains(entry.name),
                  let server = entry.server else {
                skipped.append(entry.name)
                continue
            }
            names.insert(entry.name)
            servers.append(server)
        }
        return Preview(servers: servers, skipped: skipped)
    }

    private struct Entry: Decodable {
        let name: String
        let enabled: Bool
        let transport: Transport

        var server: MCPServerConfig? {
            guard enabled else { return nil }
            switch transport.type {
            case "streamable_http":
                guard let url = transport.url,
                      let components = URLComponents(string: url),
                      let host = components.host, !host.isEmpty,
                      components.scheme?.lowercased() == "https"
                          || (components.scheme?.lowercased() == "http"
                              && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())),
                      components.user == nil, components.password == nil,
                      components.query == nil, components.fragment == nil,
                      transport.bearerTokenEnvVar == nil,
                      transport.httpHeaders?.isEmpty != false,
                      transport.envHTTPHeaders?.isEmpty != false,
                      !transport.hasHTTPHeadersHelper else { return nil }
                return MCPServerConfig(name: name, url: url, enabled: false)
            case "stdio":
                guard let command = transport.command, command.hasPrefix("/"),
                      transport.cwd == nil, transport.env?.isEmpty != false,
                      transport.envVars?.isEmpty != false else { return nil }
                return MCPServerConfig(name: name, command: command, args: transport.args ?? [], enabled: false)
            default:
                return nil
            }
        }
    }

    private struct Transport: Decodable {
        let type: String
        let command: String?
        let args: [String]?
        let cwd: String?
        let env: [String: String]?
        let envVars: [String]?
        let url: String?
        let bearerTokenEnvVar: String?
        let httpHeaders: [String: String]?
        let envHTTPHeaders: [String: String]?
        let hasHTTPHeadersHelper: Bool

        enum CodingKeys: String, CodingKey {
            case type, command, args, cwd, env, url
            case envVars = "env_vars"
            case bearerTokenEnvVar = "bearer_token_env_var"
            case httpHeaders = "http_headers"
            case envHTTPHeaders = "env_http_headers"
            case httpHeadersHelper = "http_headers_helper"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            type = try fields.decode(String.self, forKey: .type)
            command = try fields.decodeIfPresent(String.self, forKey: .command)
            args = try fields.decodeIfPresent([String].self, forKey: .args)
            cwd = try fields.decodeIfPresent(String.self, forKey: .cwd)
            env = try fields.decodeIfPresent([String: String].self, forKey: .env)
            envVars = try fields.decodeIfPresent([String].self, forKey: .envVars)
            url = try fields.decodeIfPresent(String.self, forKey: .url)
            bearerTokenEnvVar = try fields.decodeIfPresent(String.self, forKey: .bearerTokenEnvVar)
            httpHeaders = try fields.decodeIfPresent([String: String].self, forKey: .httpHeaders)
            envHTTPHeaders = try fields.decodeIfPresent([String: String].self, forKey: .envHTTPHeaders)
            hasHTTPHeadersHelper = try fields.contains(.httpHeadersHelper) && !fields.decodeNil(forKey: .httpHeadersHelper)
        }
    }
}

extension MCPServerConfig {
    /// Split a local launcher argument list without invoking a shell or
    /// expanding variables. Preserve empty quoted arguments and literal paths.
    static func parseArguments(_ input: String) -> [String]? {
        var arguments: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        var started = false
        for character in input {
            if escaped {
                if character != "\\" && character != "\"" && character != "'" && !character.isWhitespace {
                    current.append("\\")
                }
                current.append(character)
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
                started = true
            } else if let delimiter = quote {
                if character == delimiter { quote = nil }
                else { current.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character.isWhitespace {
                if started { arguments.append(current) }
                current = ""
                started = false
            } else {
                current.append(character)
                started = true
            }
        }
        guard !escaped, quote == nil else { return nil }
        if started { arguments.append(current) }
        return arguments
    }
}
