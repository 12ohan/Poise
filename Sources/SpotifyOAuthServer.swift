// Excluded from the Mac App Store build: the Spotify OAuth / Web API pre-fetch path
// needs a loopback HTTP listener (network.server) and Keychain storage. The App Store
// build ships neither entitlement, and Spotify still works there via AppleScript
// (now-playing + transport) — only queue pre-fetch is unavailable.
#if !APP_STORE
import Foundation
import Network

/// Tiny single-shot HTTP listener that handles Spotify's OAuth redirect.
/// Spotify redirects the user's browser to `http://127.0.0.1:38123/cb?code=…&state=…`
/// after they grant permission. We read that one request, send back a friendly
/// HTML page that says "you can close this tab", and return the parsed code.
final class SpotifyOAuthServer: Sendable {
    private let port: NWEndpoint.Port
    private let queue = DispatchQueue(label: "com.12ohan.Poise.oauth", qos: .userInitiated)
    private let state = SessionState()

    /// Synchronizes `listener`, `resumed`, and `continuation` across Network callbacks,
    /// timeout watchdogs, and `stop()` (RT-10: zero strict-concurrency warnings/races).
    private final class SessionState: @unchecked Sendable {
        private let lock = NSLock()
        private var listener: NWListener?
        private var continuation: CheckedContinuation<String, Error>?
        private var finished = false

        func begin(listener: NWListener, continuation: CheckedContinuation<String, Error>) {
            lock.lock()
            let previous = self.listener
            self.listener = listener
            self.continuation = continuation
            self.finished = false
            lock.unlock()
            previous?.cancel()
        }

        func finish(with result: Result<String, Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let activeListener = listener
            let cont = continuation
            listener = nil
            continuation = nil
            lock.unlock()

            activeListener?.cancel()
            switch result {
            case .success(let code): cont?.resume(returning: code)
            case .failure(let err):  cont?.resume(throwing: err)
            }
        }

        func stop() {
            finish(with: .failure(OAuthError.cancelled))
        }
    }

    init(port: UInt16) {
        self.port = NWEndpoint.Port(rawValue: port) ?? 38123
    }

    /// Starts the server. Returns the OAuth `code` (and matches the `expectedState`)
    /// when the browser hits /cb. Times out after `timeout` seconds.
    func waitForCode(expectedState: String, timeout: TimeInterval = 120) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            do {
                let params = NWParameters.tcp
                let listener = try NWListener(using: params, on: port)
                state.begin(listener: listener, continuation: cont)

                let sessionState = self.state
                let ioQueue = self.queue

                listener.newConnectionHandler = { conn in
                    conn.start(queue: ioQueue)
                    Self.readRequest(on: conn) { rawRequest in
                        // Ignore speculative empty connections or non-callback browser requests (e.g. /favicon.ico)
                        // so they don't abort the OAuth flow before Spotify's /cb redirect arrives.
                        guard Self.isCallbackRequest(rawRequest) else {
                            if rawRequest.isEmpty {
                                conn.cancel()
                            } else {
                                Self.sendHTTPResponse(status: "404 Not Found", body: "", on: conn) {
                                    conn.cancel()
                                }
                            }
                            return
                        }
                        let (code, returnedState) = Self.parseCodeAndState(from: rawRequest)
                        let success = code != nil && returnedState == expectedState
                        let body = success
                            ? "<!doctype html><meta charset=utf-8><title>" + L.t("Connected", "Bağlandı") + "</title><body style='font:16px -apple-system;text-align:center;margin-top:80px;color:#1db954'>" + L.t("✓ Poise connected to Spotify.", "✓ Poise Spotify'a bağlandı.") + "<br><span style='color:#666;font-size:13px'>" + L.t("You can close this tab.", "Bu sekmeyi kapatabilirsin.") + "</span></body>"
                            : "<!doctype html><meta charset=utf-8><title>" + L.t("Error", "Hata") + "</title><body style='font:16px -apple-system;text-align:center;margin-top:80px;color:#c00'>" + L.t("✗ Connection failed.", "✗ Bağlantı başarısız.") + "<br><span style='color:#666;font-size:13px'>" + L.t("Go back to Poise and try again.", "Poise'a geri dönüp tekrar dene.") + "</span></body>"
                        Self.sendHTTPResponse(status: "200 OK", body: body, on: conn) {
                            conn.cancel()
                            if let code, returnedState == expectedState {
                                sessionState.finish(with: .success(code))
                            } else {
                                sessionState.finish(with: .failure(OAuthError.invalidCallback))
                            }
                        }
                    }
                }

                listener.stateUpdateHandler = { listenerState in
                    if case .failed(let err) = listenerState {
                        sessionState.finish(with: .failure(err))
                    }
                }

                listener.start(queue: ioQueue)

                // Timeout watchdog
                ioQueue.asyncAfter(deadline: .now() + timeout) {
                    sessionState.finish(with: .failure(OAuthError.timeout))
                }
            } catch {
                cont.resume(throwing: error)
            }
        }
    }

    func stop() {
        state.stop()
    }

    // MARK: - HTTP helpers

    private static func readRequest(on conn: NWConnection, completion: @escaping @Sendable (String) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            completion(raw)
        }
    }

    private static func isCallbackRequest(_ request: String) -> Bool {
        guard let firstLine = request.components(separatedBy: "\r\n").first,
              let pathPart = firstLine.components(separatedBy: " ").dropFirst().first
        else { return false }
        let path = pathPart.components(separatedBy: "?").first ?? ""
        return path == "/cb"
    }

    private static func sendHTTPResponse(status: String, body: String, on conn: NWConnection, completion: @escaping @Sendable () -> Void) {
        let response = """
        HTTP/1.1 \(status)\r
        Content-Type: text/html; charset=utf-8\r
        Content-Length: \(body.utf8.count)\r
        Connection: close\r
        \r
        \(body)
        """
        conn.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
            completion()
        })
    }

    private static func parseCodeAndState(from request: String) -> (code: String?, state: String?) {
        // First line: "GET /cb?code=…&state=… HTTP/1.1"
        guard let firstLine = request.components(separatedBy: "\r\n").first,
              let pathPart = firstLine.components(separatedBy: " ").dropFirst().first,
              let query = pathPart.components(separatedBy: "?").dropFirst().first
        else { return (nil, nil) }

        var pairs: [String: String] = [:]
        for kv in query.components(separatedBy: "&") {
            let parts = kv.components(separatedBy: "=")
            if parts.count == 2 {
                pairs[parts[0]] = parts[1].removingPercentEncoding ?? parts[1]
            }
        }
        return (pairs["code"], pairs["state"])
    }

    enum OAuthError: LocalizedError, Sendable {
        case invalidCallback
        case timeout
        case cancelled
        var errorDescription: String? {
            switch self {
            case .invalidCallback: return L.t("Invalid response from Spotify (state mismatch).", "Spotify'dan geçersiz yanıt geldi (state uyuşmuyor).")
            case .timeout:         return L.t("Authorization took longer than 2 minutes and was cancelled.", "Yetkilendirme 2 dakikadan uzun sürdü, iptal edildi.")
            case .cancelled:       return L.t("Authorization was cancelled.", "Yetkilendirme iptal edildi.")
            }
        }
    }
}
#endif
