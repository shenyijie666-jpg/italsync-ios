import SwiftUI

struct SettingsSheetView: View {
    @EnvironmentObject var vm: LectureViewModel
    @ObservedObject var whisperManager: WhisperLocalManager
    @Environment(\.dismiss) private var dismiss

    @State private var testing = false
    @State private var testStatus: String? = nil
    @State private var testOk = false
    @State private var testingDg = false
    @State private var dgStatus: String? = nil
    @State private var dgOk = false

    private let models = [
        "gemini-3.5-flash-lite",
        "gemini-3.5-flash",
        "gemini-4-carbon"
    ]

    private let deepseekModels = [
        "deepseek-chat",
        "deepseek-reasoner"
    ]

    private let whisperVariants: [(String, String)] = [
        ("openai_whisper-base", "WhisperKit Base（约 145 MB · 极速）"),
        ("openai_whisper-small", "WhisperKit Small（约 250 MB · 更准）")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("智能混合模式（网络波动自动切离线）") {
                    Picker("收音模式", selection: $vm.settings.speechEngineMode) {
                        ForEach(SpeechEngineMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text("推荐「智能切换」：网络好时自动用 Deepgram 极速收音；教室网络波动或断网时，0 秒无缝切到本地离线模型，网络恢复自动切回。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("本地离线包管理（对标 LecSync 本地模式）") {
                    // 1. Independent Local WhisperKit Speech Model
                    Picker("离线语音模型", selection: $vm.settings.whisperModelVariant) {
                        ForEach(whisperVariants, id: \.0) { id, title in
                            Text(title).tag(id)
                        }
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("独立本地语音识别模型")
                                .font(.subheadline.bold())
                            Text(whisperManager.downloadStatus)
                                .font(.caption)
                                .foregroundStyle(whisperManager.isDownloaded ? Color.green : Color.orange)
                        }
                        Spacer()
                        if whisperManager.isDownloading {
                            ProgressView()
                        } else if whisperManager.isDownloaded {
                            Button("删除", role: .destructive) {
                                whisperManager.deleteModel()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        } else {
                            Button("下载") {
                                Task {
                                    await whisperManager.downloadAndLoad(modelVariant: vm.settings.whisperModelVariant)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    // 2. Apple Native Offline Translation Pack (Italiano <-> 中文)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Italiano ⇆ 中文 离线翻译包")
                                .font(.subheadline.bold())
                            Text(vm.offlinePackStatusText)
                                .font(.caption)
                                .foregroundStyle(vm.isOfflinePackInstalled ? Color.green : Color.orange)
                        }
                        Spacer()
                        if vm.isOfflinePackInstalled {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.green)
                                .font(.title3)
                        } else {
                            Button("下载") {
                                dismiss()
                                vm.triggerOfflinePackDownload()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }

                    Toggle("定稿后由 Gemini AI 自动语境精翻", isOn: $vm.settings.aiAutoPolish)
                }
                .onAppear {
                    Task { await vm.checkOfflinePacksStatus() }
                }

                Section("Deepgram 云端收音 Key（送 $200 免费）") {
                    SecureField("粘贴 Deepgram API Key", text: $vm.settings.deepgramApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            testingDg = true
                            dgStatus = nil
                            do {
                                try await DeepgramNativeClient.testKey(vm.settings.deepgramApiKey)
                                dgOk = true
                                dgStatus = "Deepgram 连接成功！"
                            } catch {
                                dgOk = false
                                dgStatus = "连接失败：\(error.localizedDescription)"
                            }
                            testingDg = false
                        }
                    } label: {
                        HStack {
                            Text(testingDg ? "测试中…" : "测试 Deepgram 连接")
                            if testingDg { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(testingDg || vm.settings.deepgramApiKey.trimmingCharacters(in: .whitespaces).isEmpty)

                    if let dgStatus {
                        Text(dgStatus)
                            .font(.caption)
                            .foregroundStyle(dgOk ? Color.green : Color.red)
                    }
                }

                Section("AI 翻译与笔记引擎（支持 Gemini / DeepSeek 切换）") {
                    Picker("AI 服务商", selection: $vm.settings.aiProvider) {
                        ForEach(AIProvider.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)

                    if vm.settings.aiProvider == .deepseek {
                        SecureField("粘贴 DeepSeek API Key (sk-...)", text: $vm.settings.deepseekApiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Picker("DeepSeek 模型", selection: $vm.settings.deepseekModel) {
                            ForEach(deepseekModels, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }

                        Text("可在 platform.deepseek.com 用微信/支付宝充值使用，中文地道且几乎无限流。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        SecureField("粘贴 Gemini API Key (AIzaSy...)", text: $vm.settings.geminiApiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Picker("Gemini 模型", selection: $vm.settings.geminiModel) {
                            ForEach(models, id: \.self) { m in
                                Text(m).tag(m)
                            }
                        }
                    }

                    Button {
                        Task {
                            testing = true
                            testStatus = nil
                            do {
                                let reply = try await GeminiService.testConnection(
                                    apiKey: vm.settings.activeAiKey,
                                    model: vm.settings.activeAiModel,
                                    provider: vm.settings.aiProvider
                                )
                                testOk = true
                                testStatus = "\(vm.settings.aiProvider.label) 连接成功！回复：\(reply)"
                            } catch {
                                testOk = false
                                testStatus = error.localizedDescription
                            }
                            testing = false
                        }
                    } label: {
                        HStack {
                            Text(testing ? "测试中…" : "测试 \(vm.settings.aiProvider.label) 连接")
                            if testing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(testing || vm.settings.activeAiKey.isEmpty)

                    if let status = testStatus {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(testOk ? Color.green : Color.red)
                    }
                }

                Section("阅读显示") {
                    Picker("字幕字号", selection: $vm.settings.fontSizeLevel) {
                        Text("小").tag(0)
                        Text("中").tag(1)
                        Text("大").tag(2)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("模型与离线包设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        vm.saveAll()
                        dismiss()
                    }
                }
            }
        }
    }
}

struct GlossarySheetView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedPackId: String = "preset-academic"
    @State private var itWord = ""
    @State private var zhWord = ""

    private var currentPack: GlossaryPack? {
        vm.glossaries.first(where: { $0.id == selectedPackId }) ?? vm.glossaries.first
    }

    var body: some View {
        NavigationStack {
            List {
                Section("选择当前课程离线词包") {
                    ForEach(vm.glossaries) { pack in
                        Button {
                            selectedPackId = pack.id
                            vm.selectGlossary(pack.id)
                        } label: {
                            HStack {
                                Text(pack.name)
                                    .foregroundStyle(Color.primary)
                                Spacer()
                                if vm.activeSession.glossaryPackId == pack.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.blue)
                                }
                            }
                        }
                    }
                }

                if let pack = currentPack {
                    Section("添加自定义意大利语术语") {
                        HStack {
                            TextField("意大利语", text: $itWord)
                            TextField("中文译法", text: $zhWord)
                            Button("添加") {
                                let it = itWord.trimmingCharacters(in: .whitespaces)
                                let zh = zhWord.trimmingCharacters(in: .whitespaces)
                                guard !it.isEmpty && !zh.isEmpty else { return }
                                vm.addGlossaryTerm(packId: pack.id, italian: it, chinese: zh)
                                itWord = ""
                                zhWord = ""
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }

                    Section("词条列表（\(pack.items.count)）") {
                        ForEach(pack.items) { item in
                            HStack {
                                Text(item.italian)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(Color.blue)
                                Spacer()
                                Text(item.chinese)
                                    .font(.subheadline)
                            }
                        }
                        .onDelete { offsets in
                            for idx in offsets {
                                vm.deleteGlossaryTerm(packId: pack.id, itemId: pack.items[idx].id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("离线专业词包")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                selectedPackId = vm.activeSession.glossaryPackId ?? vm.glossaries.first?.id ?? "preset-academic"
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
