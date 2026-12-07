import Foundation

/// Native iOS URLSessionWebSocketTask client for Deepgram Nova-3
/// Uses URLSessionWebSocketDelegate.didOpenWithProtocol so onConnected ONLY fires
/// when the handshake truly succeeds (never interrupting local WhisperKit on failed reconnects!)
final class DeepgramNativeClient: NSObject, URLSessionWebSocketDelegate {
    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var keepAliveTimer: Timer?
    private var isConnected = false
    private var accumulatedFinal = ""

    var onConnected: (() -> Void)?
    var onInterim: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onDisconnected: ((String?) -> Void)?

    func connect(apiKey: String, direction: DirectionMode, keyterms: [String]) {
        disconnect(notify: false)

        let lang = direction == .zhToIt ? "zh" : "it"
        let model = direction == .zhToIt ? "nova-2" : "nova-3"

        var comps = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        comps.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "language", value: lang),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "endpointing", value: "350"),
            URLQueryItem(name: "utterance_end_ms", value: "950")
        ]

        guard let url = comps.url else {
            onDisconnected?("无效的 Deepgram 地址")
            return
        }

        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 8

        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        let sess = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = sess

        let wsTask = sess.webSocketTask(with: req)
        self.task = wsTask
        wsTask.resume()
    }

    // Called ONLY when Deepgram truly accepts the WebSocket connection!
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === self.task else { return }
        self.isConnected = true
        DispatchQueue.main.async {
            self.onConnected?()
            self.keepAliveTimer?.invalidate()
            self.keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
                self?.sendKeepAlive()
            }
        }
        self.receiveLoop()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard webSocketTask === self.task else { return }
        disconnect(notify: true, reason: "连接已关闭 (\(closeCode.rawValue))")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return }
        if let error {
            disconnect(notify: true, reason: error.localizedDescription)
        }
    }

    func sendPCM16(_ data: Data) {
        guard isConnected, let task else { return }
        task.send(.data(data)) { [weak self] error in
            if let error {
                self?.disconnect(notify: true, reason: error.localizedDescription)
            }
        }
    }

    private func sendKeepAlive() {
        guard isConnected, let task else { return }
        task.send(.string("{\"type\":\"KeepAlive\"}")) { _ in }
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleJSON(text)
                }
                if self.isConnected {
                    self.receiveLoop()
                }
            case .failure(let error):
                self.disconnect(notify: true, reason: error.localizedDescription)
            }
        }
    }

    private func handleJSON(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        if type == "UtteranceEnd" {
            flushAccumulated()
            return
        }

        guard type == "Results",
              let channel = obj["channel"] as? [String: Any],
              let alts = channel["alternatives"] as? [[String: Any]],
              let transcript = (alts.first?["transcript"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty else { return }

        let isFinal = (obj["is_final"] as? Bool) ?? false
        let speechFinal = (obj["speech_final"] as? Bool) ?? false

        if isFinal {
            accumulatedFinal = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            if speechFinal || accumulatedFinal.count >= 85 {
                flushAccumulated()
            } else {
                let preview = accumulatedFinal
                DispatchQueue.main.async { self.onInterim?(preview) }
            }
        } else {
            let preview = accumulatedFinal.isEmpty ? transcript : "\(accumulatedFinal) \(transcript)"
            DispatchQueue.main.async { self.onInterim?(preview) }
        }
    }

    private func flushAccumulated() {
        let trimmed = accumulatedFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        accumulatedFinal = ""
        DispatchQueue.main.async { self.onFinal?(trimmed) }
    }

    func disconnect(notify: Bool = false, reason: String? = nil) {
        let wasConnected = isConnected
        isConnected = false
        DispatchQueue.main.async {
            self.keepAliveTimer?.invalidate()
            self.keepAliveTimer = nil
        }
        flushAccumulated()
        let oldTask = task
        task = nil
        oldTask?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        session = nil
        if notify || wasConnected {
            DispatchQueue.main.async {
                self.onDisconnected?(reason)
            }
        }
    }

    static func testKey(_ apiKey: String) async throws {
        let url = URL(string: "wss://api.deepgram.com/v1/listen?model=nova-3&language=it&encoding=linear16&sample_rate=16000")!
        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        let sess = URLSession(configuration: .default)
        let ws = sess.webSocketTask(with: req)
        ws.resume()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ws.sendPing { err in
                ws.cancel(with: .normalClosure, reason: nil)
                sess.invalidateAndCancel()
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }
}
