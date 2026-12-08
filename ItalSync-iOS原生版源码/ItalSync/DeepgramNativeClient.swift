import Foundation

/// Gemini AI Engine for:
/// 1. Pass-2 Context-Aware Natural Translation Polish (with active Italian Glossary)
/// 2. Ultra-fast Live Interim Streaming Preview (fastPreview mode)
/// 3. LecSync-style Structured Lecture Notes (Summary, Outline, Key Terms, Review Questions)
/// 4. AI Classroom Q&A Tutor & Speaker Diarization
enum GeminiService {
    private static let base = "https://generativelanguage.googleapis.com/v1beta/models"

    static func testConnection(apiKey: String, model: String) async throws -> String {
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": "Say Ciao! in 2 words."]]]],
            "generationConfig": ["maxOutputTokens": 20]
        ]
        let text = try await requestText(apiKey: apiKey, model: model, body: body)
        return text.isEmpty ? "OK" : text
    }

    static func polishTranslation(
        apiKey: String,
        model: String,
        original: String,
        direction: DirectionMode,
        glossary: [GlossaryItem],
        recentContext: String
    ) async throws -> String {
        let dirDesc = direction == .zhToIt
            ? "将用户的中文实时语音片段精准、地道地翻译成意大利语。"
            : "将用户的意大利语实时语音片段精准、流畅地翻译成自然简体中文（适合中国留学生阅读，去除机翻腔）。"

        let glossHint = glossary.isEmpty
            ? ""
            : "\n【专业术语表（必须优先使用）】：\n" + glossary.prefix(30).map { "\($0.italian)=\($0.chinese)" }.joined(separator: "; ")

        let ctxHint = recentContext.isEmpty ? "" : "\n【前文参考（仅用于理解语境，绝对禁止重复翻译前文内容）】：\n\(recentContext)"

        let sysPrompt = """
        你是一名专业的实时同声传译引擎。\(dirDesc)
        严格遵守以下规则：
        1. 输入是实时语音识别切分出的片段，经常是不完整的半句话（可能缺少主语或动词）。请顺着语境直接译出对应的半句，不要强行补全，也绝对不要输出“这句话没有动词”、“句子不完整”等任何报错、语法点评或解释。
        2. 只翻译用户发送的当前原文，绝对不要把【前文参考】里的内容再重复翻译一遍。
        3. 只输出纯译文，不要加引号、前缀或多余标点。\(glossHint)\(ctxHint)
        """

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sysPrompt]]],
            "contents": [["role": "user", "parts": [["text": original]]]],
            "generationConfig": ["temperature": 0.1, "maxOutputTokens": 256]
        ]
        return try await requestText(apiKey: apiKey, model: model, body: body)
    }

    /// Real-time SSE Streaming Gemini Translation
    static func streamTranslate(
        apiKey: String,
        model: String,
        original: String,
        direction: DirectionMode,
        glossary: [GlossaryItem],
        recentContext: String,
        fastPreview: Bool = false,
        onToken: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let sysPrompt: String
        if fastPreview {
            sysPrompt = direction == .zhToIt
                ? "把这段实时语音片段直接翻译成自然意大利语，只输出译文，不要解释或报错。"
                : "把这段意大利语实时语音片段直接翻译成自然简体中文，只输出译文，不要解释或报错。"
        } else {
            let dirDesc = direction == .zhToIt
                ? "将用户的中文实时语音片段精准、地道地翻译成意大利语。"
                : "将用户的意大利语实时语音片段精准、流畅地翻译成自然简体中文（去除机翻腔）。"

            let glossHint = glossary.isEmpty
                ? ""
                : "\n【专业术语表（必须优先使用）】：\n" + glossary.prefix(20).map { "\($0.italian)=\($0.chinese)" }.joined(separator: "; ")

            let ctxHint = recentContext.isEmpty ? "" : "\n【前文参考（仅用于理解语境和衔接，绝对禁止重复翻译前文内容）】：\n\(recentContext)"

            sysPrompt = """
            你是一名专业的实时同声传译引擎。\(dirDesc)
            严格遵守以下规则：
            1. 输入是实时语音识别切分出的片段，经常是不完整的半句话（可能缺少主语或动词）。请顺着语境直接译出对应的半句，不要强行补全，也绝对不要输出“这句话没有动词”、“句子不完整”等任何报错、语法点评或解释。
            2. 只翻译用户发送的当前原文，绝对不要把【前文参考】里的内容再重复翻译一遍。
            3. 只输出纯译文，不要加引号、前缀或多余标点。\(glossHint)\(ctxHint)
            """
        }

        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        guard let url = URL(string: "\(base)/\(encodedModel):streamGenerateContent?alt=sse&key=\(encodedKey)") else {
            throw NSError(domain: "Gemini", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效地址"])
        }

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sysPrompt]]],
            "contents": [["role": "user", "parts": [["text": original]]]],
            "generationConfig": ["temperature": 0.1, "maxOutputTokens": fastPreview ? 128 : 256]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 15

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            throw NSError(domain: "Gemini", code: code, userInfo: [NSLocalizedDescriptionKey: "Gemini 流式翻译错误 (\(code))"])
        }

        var full = ""
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("data:") else { continue }
            let jsonStr = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !jsonStr.isEmpty, jsonStr != "[DONE]",
                  let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = obj["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let delta = parts.first?["text"] as? String,
                  !delta.isEmpty else { continue }

            full += delta
            let snapshot = full.trimmingCharacters(in: .whitespacesAndNewlines)
            if !snapshot.isEmpty {
                await onToken(snapshot)
            }
        }
        return full.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func generateLectureNotes(
        apiKey: String,
        model: String,
        title: String,
        segments: [TranscriptSegment],
        glossary: [GlossaryItem]
    ) async throws -> LectureNotes {
        let transcript = segments.enumerated().map { idx, s in
            "\(idx + 1). [原文] \(s.original)\n   [译文] \(s.translation)"
        }.joined(separator: "\n")

        let gloss = glossary.prefix(30).map { "\($0.italian)=\($0.chinese)" }.joined(separator: "; ")
        let prompt = """
        你是服务于意大利中国留学生的智能学习助手（对标 LecSync 课后笔记）。
        请根据课程《\(title)》的双语实录，生成高质量中文结构化笔记。
        \(gloss.isEmpty ? "" : "参考词表：\(gloss)")

        课堂实录：
        \(transcript)

        请严格输出 JSON，包含：
        - summary: 2~4句中文核心总结
        - outline: 数组，每项含 title 和 bullets(数组)
        - keyTerms: 数组，每项含 italian, chinese, explanation
        - reviewQuestions: 字符串数组（3~5道复习思考题）
        """

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.3,
                "responseMimeType": "application/json"
            ]
        ]

        let raw = try await requestText(apiKey: apiKey, model: model, body: body)
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Gemini", code: -1, userInfo: [NSLocalizedDescriptionKey: "解析笔记 JSON 失败"])
        }

        let summary = (json["summary"] as? String) ?? "暂无总结"
        let outlineRaw = (json["outline"] as? [[String: Any]]) ?? []
        let outline = outlineRaw.map { item in
            OutlineSection(
                title: (item["title"] as? String) ?? "重点",
                bullets: (item["bullets"] as? [String]) ?? []
            )
        }
        let termsRaw = (json["keyTerms"] as? [[String: Any]]) ?? []
        let keyTerms = termsRaw.map { item in
            KeyTerm(
                italian: (item["italian"] as? String) ?? "",
                chinese: (item["chinese"] as? String) ?? "",
                explanation: (item["explanation"] as? String) ?? ""
            )
        }
        let questions = (json["reviewQuestions"] as? [String]) ?? []

        return LectureNotes(summary: summary, outline: outline, keyTerms: keyTerms, reviewQuestions: questions)
    }

    static func askAssistant(
        apiKey: String,
        model: String,
        title: String,
        segments: [TranscriptSegment],
        history: [ChatMessage],
        question: String
    ) async throws -> String {
        let transcript = segments.suffix(60).map { "原文: \($0.original) | 译文: \($0.translation)" }.joined(separator: "\n")
        let sys = """
        你是 ItalSync 的 AI 意大利语课堂助教（对标 LecSync AI 问答）。
        当前课程：《\(title)》
        请结合以下双语实录，用清晰的简体中文回答学生提问，必要时附上意大利语原词。

        【课堂实录】
        \(transcript.isEmpty ? "（当前暂无实录，请直接作为意大利语助教回答）" : transcript)
        """

        var contents: [[String: Any]] = history.suffix(8).map { msg in
            [
                "role": msg.isUser ? "user" : "model",
                "parts": [["text": msg.content]]
            ]
        }
        contents.append(["role": "user", "parts": [["text": question]]])

        let body: [String: Any] = [
            "system_instruction": ["parts": [["text": sys]]],
            "contents": contents,
            "generationConfig": ["temperature": 0.4]
        ]
        return try await requestText(apiKey: apiKey, model: model, body: body)
    }

    static func assignSpeakers(
        apiKey: String,
        model: String,
        segments: [TranscriptSegment]
    ) async throws -> [UUID: Int] {
        guard !segments.isEmpty else { return [:] }
        let numbered = segments.enumerated().map { i, s in "[\(i)] \(s.original) (\(s.translation))" }.joined(separator: "\n")
        let prompt = """
        请根据以下意大利语与中文对照实录的对话语气和问答关系，判断每条发言分别属于哪位说话人（从 0 开始编号：0=发言人1，1=发言人2，2=发言人3）。
        严格返回 JSON：{"assignments": [{"index": 0, "speaker": 0}]}

        \(numbered)
        """

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
        ]

        let raw = try await requestText(apiKey: apiKey, model: model, body: body)
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["assignments"] as? [[String: Any]] else {
            return [:]
        }

        var map: [UUID: Int] = [:]
        for item in list {
            if let idx = item["index"] as? Int,
               let spk = item["speaker"] as? Int,
               idx >= 0 && idx < segments.count && spk >= 0 {
                map[segments[idx].id] = spk
            }
        }
        return map
    }

    private static func requestText(apiKey: String, model: String, body: [String: Any]) async throws -> String {
        let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? apiKey
        guard let url = URL(string: "\(base)/\(encodedModel):generateContent?key=\(encodedKey)") else {
            throw NSError(domain: "Gemini", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 API 地址"])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        var lastError: Error?
        for attempt in 0...2 {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let candidates = obj["candidates"] as? [[String: Any]],
                   let content = candidates.first?["content"] as? [String: Any],
                   let parts = content["parts"] as? [[String: Any]],
                   let text = parts.first?["text"] as? String {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return ""
            }
            let errBody = String(data: data, encoding: .utf8) ?? ""
            lastError = NSError(
                domain: "Gemini",
                code: code,
                userInfo: [NSLocalizedDescriptionKey: "Gemini API 错误 (\(code)): \(String(errBody.prefix(160)))"]
            )
            if code == 503 || code == 429 || code == 500, attempt < 2 {
                try await Task.sleep(nanoseconds: UInt64(1_000_000_000 * (attempt + 1)))
                continue
            }
            throw lastError!
        }
        throw lastError!
    }
}
