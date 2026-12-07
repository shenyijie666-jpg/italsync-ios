import SwiftUI

struct SettingsSheetView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var testing = false
    @State private var testStatus: String? = nil
    @State private var testOk = false

    private let models = [
        "gemini-3.5-flash-lite",
        "gemini-3.5-flash",
        "gemini-4-carbon"
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("本地离线语言包引擎（0.1 秒极速 · 免费）") {
                    Toggle("优先使用苹果本地离线语音识别", isOn: $vm.settings.preferOnDeviceSpeech)
                    Toggle("定稿后由 Gemini AI 自动语境精翻", isOn: $vm.settings.aiAutoPolish)
                    Text("首次打开实时翻译时，系统会自动弹窗提示下载「意大利语」与「简体中文」官方离线翻译包，下载一次即可永久本地极速运行。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Gemini AI 配置（精翻 / 笔记 / 问答 / 区分发言人）") {
                    SecureField("粘贴 Gemini API Key (AIzaSy...)", text: $vm.settings.geminiApiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("Gemini 模型", selection: $vm.settings.geminiModel) {
                        ForEach(models, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }

                    Button {
                        Task {
                            testing = true
                            testStatus = nil
                            do {
                                let reply = try await GeminiService.testConnection(
                                    apiKey: vm.settings.geminiApiKey.trimmingCharacters(in: .whitespacesAndNewlines),
                                    model: vm.settings.geminiModel
                                )
                                testOk = true
                                testStatus = "连接成功！模型回复：\(reply)"
                            } catch {
                                testOk = false
                                testStatus = error.localizedDescription
                            }
                            testing = false
                        }
                    } label: {
                        HStack {
                            Text(testing ? "测试中…" : "测试 Gemini 连接")
                            if testing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(testing || vm.settings.geminiApiKey.trimmingCharacters(in: .whitespaces).isEmpty)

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
