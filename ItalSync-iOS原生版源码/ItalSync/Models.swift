import Foundation

enum DirectionMode: String, Codable, CaseIterable, Identifiable {
    case itToZh = "it-to-zh"
    case zhToIt = "zh-to-it"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .itToZh: return "意大利语 → 中文"
        case .zhToIt: return "中文 → 意大利语"
        }
    }

    var speechLocaleId: String {
        switch self {
        case .itToZh: return "it-IT"
        case .zhToIt: return "zh-CN"
        }
    }

    var sourceLangId: String {
        switch self {
        case .itToZh: return "it-IT"
        case .zhToIt: return "zh-Hans"
        }
    }

    var targetLangId: String {
        switch self {
        case .itToZh: return "zh-Hans"
        case .zhToIt: return "it-IT"
        }
    }
}

enum DisplayMode: String, CaseIterable {
    case bilingual = "双语"
    case zhOnly = "仅中文"
    case itOnly = "仅原文"
}

struct TranscriptSegment: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var elapsedSec: Int
    var original: String
    var translation: String
    var isAiPolished: Bool = false
    var speakerId: Int? = nil
    var keywords: [String] = []
    var bookmarked: Bool = false
}

struct OutlineSection: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var bullets: [String]
}

struct KeyTerm: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var italian: String
    var chinese: String
    var explanation: String
}

struct LectureNotes: Codable, Equatable {
    var generatedAt: Date = Date()
    var summary: String
    var outline: [OutlineSection]
    var keyTerms: [KeyTerm]
    var reviewQuestions: [String]
}

struct ChatMessage: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var isUser: Bool
    var content: String
    var timestamp: Date = Date()
}

struct GlossaryItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var italian: String
    var chinese: String
}

struct GlossaryPack: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var items: [GlossaryItem]
}

struct LectureSession: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var durationSec: Int = 0
    var direction: DirectionMode = .itToZh
    var glossaryPackId: String? = "preset-academic"
    var segments: [TranscriptSegment] = []
    var speakerNames: [Int: String] = [:]
    var notes: LectureNotes? = nil
    var chat: [ChatMessage] = []

    func speakerLabel(for speakerId: Int) -> String {
        speakerNames[speakerId] ?? "发言人 \(speakerId + 1)"
    }

    func exportMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("- 时间：\(createdAt.formatted(date: .abbreviated, time: .shortened))")
        lines.append("- 字幕条数：\(segments.count)")
        lines.append("")

        if let notes {
            lines.append("## 核心总结")
            lines.append(notes.summary)
            lines.append("")
            if !notes.outline.isEmpty {
                lines.append("## 课程大纲")
                for sec in notes.outline {
                    lines.append("### \(sec.title)")
                    for b in sec.bullets { lines.append("- \(b)") }
                    lines.append("")
                }
            }
            if !notes.keyTerms.isEmpty {
                lines.append("## 核心意大利语术语")
                for t in notes.keyTerms {
                    lines.append("- **\(t.italian)**（\(t.chinese)）：\(t.explanation)")
                }
                lines.append("")
            }
            if !notes.reviewQuestions.isEmpty {
                lines.append("## 课后复习思考题")
                for (idx, q) in notes.reviewQuestions.enumerated() {
                    lines.append("\(idx + 1). \(q)")
                }
                lines.append("")
            }
        }

        lines.append("## 双语实录")
        for seg in segments {
            let m = seg.elapsedSec / 60
            let s = seg.elapsedSec % 60
            let ts = String(format: "%02d:%02d", m, s)
            let spk = seg.speakerId.map { " · \(speakerLabel(for: $0))" } ?? ""
            let star = seg.bookmarked ? " ⭐" : ""
            lines.append("**[\(ts)\(spk)]**\(star)")
            lines.append("> \(seg.original)")
            lines.append(seg.translation)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

enum SpeechEngineMode: String, Codable, CaseIterable, Identifiable {
    case autoHybrid = "auto"
    case cloudDeepgram = "deepgram"
    case localOffline = "local"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .autoHybrid: return "智能切换"
        case .cloudDeepgram: return "云端优先"
        case .localOffline: return "纯离线"
        }
    }
}

enum ActiveEngineBadge: Equatable {
    case idle
    case cloudDeepgram
    case localWhisper
    case localApple

    var title: String {
        switch self {
        case .idle: return "就绪"
        case .cloudDeepgram: return "云端极速"
        case .localWhisper: return "本地模型"
        case .localApple: return "本地离线"
        }
    }

    var isOffline: Bool {
        self == .localWhisper || self == .localApple
    }
}

struct AppSettings: Codable, Equatable {
    var geminiApiKey: String = ""
    var deepgramApiKey: String = ""
    var geminiModel: String = "gemini-3.5-flash-lite"
    var speechEngineMode: SpeechEngineMode = .autoHybrid
    var whisperModelVariant: String = "openai_whisper-base"
    var aiAutoPolish: Bool = true
    var preferOnDeviceSpeech: Bool = true
    var fontSizeLevel: Int = 1 // 0=小, 1=中, 2=大
}
