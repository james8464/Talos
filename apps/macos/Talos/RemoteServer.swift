import Foundation
import Network
import AppKit

@MainActor
final class RemoteServer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = String(localized: "Off")
    @Published private(set) var url: String?
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: "remoteEnabled")
            enabled ? start() : stop()
        }
    }
    @Published var port: Int {
        didSet {
            port = min(max(port, 1024), 65535)
            defaults.set(port, forKey: "remotePort")
            if listener != nil { restart() }
        }
    }
    @Published private(set) var token: String {
        didSet { defaults.set(token, forKey: "remoteToken") }
    }

    var onText: ((String) async -> Bool)?
    var onStop: (() -> Void)?
    var onCompact: (() -> Void)?
    var statusProvider: (() -> [String: Any])?

    private let defaults: UserDefaults
    private let loopbackOnly: Bool
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "app.talos.remote")

    init(defaults: UserDefaults = .standard, loopbackOnly: Bool = false) {
        self.defaults = defaults
        self.loopbackOnly = loopbackOnly
        let storedPort = defaults.object(forKey: "remotePort") as? Int ?? 8787
        port = min(max(storedPort, 1024), 65535)
        enabled = defaults.bool(forKey: "remoteEnabled")
        if let stored = defaults.string(forKey: "remoteToken"), !stored.isEmpty {
            token = stored
        } else {
            token = Self.randomToken()
            defaults.set(token, forKey: "remoteToken")
        }
        if enabled {
            start()
        }
    }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                status = String(localized: "Invalid port")
                return
            }
            let listener: NWListener
            if loopbackOnly {
                // Isolated clients can request an OS-assigned loopback port.
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                listener = try NWListener(using: parameters)
            } else {
                listener = try NWListener(using: parameters, on: nwPort)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.running = true
                        self.status = String(localized: "Serving on \(self.address)")
                        self.url = "http://\(self.address):\(listener.port?.rawValue ?? nwPort.rawValue)/#token=\(self.token)"
                    case .failed(let error):
                        self.running = false
                        self.status = error.localizedDescription
                        self.url = nil
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.running = false
                        self.status = String(localized: "Off")
                        self.url = nil
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                Task { @MainActor in
                    guard let self, let listener, self.listener === listener else {
                        connection.cancel()
                        return
                    }
                    self.handle(connection, listener: listener)
                }
            }
            self.listener = listener
            listener.start(queue: queue)
            status = String(localized: "Starting…")
        } catch {
            status = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
        status = String(localized: "Off")
        url = nil
    }

    func setEnabled(_ value: Bool) {
        enabled = value
    }

    func restart() {
        stop()
        start()
    }

    func regenerateToken() {
        token = Self.randomToken()
        if running { restart() }
    }

    private var address: String {
        if loopbackOnly { return "127.0.0.1" }
        return Host.current().addresses.first { address in
            address.contains(".") && !address.hasPrefix("127.") && address != "0.0.0.0"
        } ?? "127.0.0.1"
    }

    private func handle(_ connection: NWConnection, listener: NWListener) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak connection] in connection?.cancel() }
        receive(connection, listener: listener, buffer: Data())
    }

    private func receive(_ connection: NWConnection, listener: NWListener, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, complete, error in
            var buffer = buffer
            if let data { buffer.append(data) }
            let frame = Self.parse(buffer)
            Task { @MainActor [buffer] in
                guard let self, self.listener === listener else {
                    connection.cancel()
                    return
                }
                switch frame {
                case .invalid:
                    self.respond(connection, status: 400, contentType: "text/plain", body: "Bad request")
                case let .request(header, body):
                    await self.route(connection: connection, header: header, body: body)
                case .incomplete:
                    if complete || error != nil { connection.cancel() }
                    else { self.receive(connection, listener: listener, buffer: buffer) }
                }
            }
        }
    }

    enum Frame: Equatable, Sendable {
        case incomplete
        case invalid
        case request(String, Data)
    }

    nonisolated static func parse(_ buffer: Data) -> Frame {
        let headerLimit = 16_384
        guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > headerLimit ? .invalid : .incomplete
        }
        guard separator.upperBound <= headerLimit,
              let header = String(data: buffer[..<separator.lowerBound], encoding: .utf8) else { return .invalid }
        var length: Int?
        for line in header.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            switch line[..<colon].lowercased() {
            case "transfer-encoding": return .invalid
            case "content-length":
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard length == nil, let size = Int(value), (0...1_048_576).contains(size) else { return .invalid }
                length = size
            default: continue
            }
        }
        let body = buffer[separator.upperBound...]
        guard body.count >= (length ?? 0) else { return .incomplete }
        return .request(header, Data(body.prefix(length ?? 0)))
    }

    private func route(connection: NWConnection, header: String, body: Data) async {
        let lines = header.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            respond(connection, status: 400, contentType: "text/plain", body: "Bad request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            respond(connection, status: 400, contentType: "text/plain", body: "Bad request")
            return
        }
        let method = String(parts[0])
        let target = String(parts[1])
        let components = URLComponents(string: "http://localhost\(target)")
        let path = components?.path ?? "/"
        let queryToken = components?.queryItems?.first(where: { $0.name == "token" })?.value
        let auth = queryToken
            ?? lines.first(where: { $0.lowercased().hasPrefix("authorization: bearer ") })
                .map { String($0.dropFirst("authorization: bearer ".count)) }
        let authorized = !token.isEmpty && auth == token

        if method == "GET" && path == "/" {
            respond(connection, status: 200, contentType: "text/html; charset=utf-8", body: page)
            return
        }
        guard authorized else {
            respond(connection, status: 401, contentType: "application/json", body: "{\"error\":\"unauthorized\"}")
            return
        }

        switch (method, path) {
        case ("GET", "/api/status"):
            let status = statusProvider?() ?? [:]
            respond(connection, status: 200, contentType: "application/json", body: json(status))
        case ("POST", "/api/send"):
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let text = object["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                respond(connection, status: 400, contentType: "application/json", body: "{\"error\":\"text required\"}")
                return
            }
            // A rejected prompt must stay in the remote composer's draft.
            guard await onText?(text) == true else {
                respond(connection, status: 409, contentType: "application/json", body: #"{"error":"not accepted"}"#)
                return
            }
            respond(connection, status: 202, contentType: "application/json", body: "{\"ok\":true}")
        case ("POST", "/api/stop"):
            onStop?()
            respond(connection, status: 200, contentType: "application/json", body: "{\"ok\":true}")
        case ("POST", "/api/compact"):
            onCompact?()
            respond(connection, status: 200, contentType: "application/json", body: "{\"ok\":true}")
        default:
            respond(connection, status: 404, contentType: "text/plain", body: "Not found")
        }
    }

    private func respond(_ connection: NWConnection, status: Int, contentType: String, body: String) {
        let data = Data(body.utf8)
        let header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 401 ? "Unauthorized" : status == 202 ? "Accepted" : "Error")\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(data.count)\r\n"
            + "Connection: close\r\n"
            + "Cache-Control: no-store\r\n"
            + "Referrer-Policy: no-referrer\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "\r\n"
        var response = Data(header.utf8)
        response.append(data)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private var page: String {
        """
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Talos</title>
        <style>
        :root { color-scheme: dark; }
        body { margin:0; background:#15171a; color:#eee; font:16px -apple-system,system-ui,sans-serif; }
        main { max-width: 680px; margin: 0 auto; padding: 24px; }
        h1 { font-size: 24px; margin: 0 0 4px; color:#d48c45; }
        .sub { color:#999; font-size:13px; margin-bottom:20px; }
        #status { white-space: pre-wrap; }
        .card { background:#1d2024; border:1px solid #30343a; border-radius:12px; padding:14px; margin:12px 0; }
        textarea { width:100%; min-height:120px; box-sizing:border-box; background:#111317; color:#eee; border:1px solid #34383f; border-radius:8px; padding:10px; font:15px inherit; }
        button { background:#b87333; color:#fff; border:0; border-radius:8px; padding:10px 16px; font-weight:600; margin-right:8px; }
        button.secondary { background:#2c3036; color:#ddd; }
        pre { white-space:pre-wrap; word-break:break-word; color:#bbb; font-size:13px; }
        </style></head>
        <body><main>
        <h1>Talos</h1><div class="sub">Remote task control</div>
        <div class="card" id="status">Connecting…</div>
        <div class="card">
          <textarea id="text" placeholder="Send a message to the current task…"></textarea>
          <div style="margin-top:10px">
            <button onclick="send()">Send</button>
            <button class="secondary" onclick="stopTask()">Stop</button>
            <button class="secondary" onclick="compact()">Compact</button>
          </div>
        </div>
        </main>
        <script>
        const token = new URLSearchParams(location.hash.slice(1)).get('token')
          || new URLSearchParams(location.search).get('token') || '';
        const statusBox = document.getElementById('status');
        async function api(path, body) {
          const headers = { Authorization: 'Bearer ' + token };
          if (body) headers['Content-Type'] = 'application/json';
          const r = await fetch('/api/' + path, { method: path === 'status' ? 'GET' : 'POST', headers, body });
          if (r.status === 409) throw new Error('Message not accepted. Check the current conversation on your Mac.');
          if (!r.ok) throw new Error(r.status === 401 ? 'Invalid token. Scan the current QR code.' : 'Request failed (' + r.status + ')');
          return r.json();
        }
        let refreshGeneration = 0;
        let appliedGeneration = 0;
        // A newer request may still be pending on a slow connection.
        function showStatus(generation, text) {
          if (generation < appliedGeneration) return;
          appliedGeneration = generation;
          statusBox.textContent = text;
        }
        async function refresh() {
          const generation = ++refreshGeneration;
          try {
            const d = await api('status');
            showStatus(generation, [d.project || 'Project', d.model || '',
              'State: ' + (d.streaming ? 'Working' : 'Idle'),
              'Queue: ' + (d.queue || 0), d.context || ''].join('\\n'));
          } catch (e) {
            showStatus(generation, e.message);
          }
        }
        async function action(name, body) {
          try { await api(name, body); refresh(); return true; }
          catch (e) { showStatus(++refreshGeneration, e.message); return false; }
        }
        async function send() {
          const input = document.getElementById('text');
          const text = input.value;
          if (!text.trim() || input.disabled) return;
          input.disabled = true;
          if (await action('send', JSON.stringify({text}))) input.value = '';
          input.disabled = false;
        }
        function stopTask() { action('stop'); }
        function compact() { action('compact'); }
        refresh(); setInterval(refresh, 2500);
        </script></body></html>
        """
    }

    private func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private static func randomToken() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<28).map { _ in alphabet.randomElement()! })
    }
}
