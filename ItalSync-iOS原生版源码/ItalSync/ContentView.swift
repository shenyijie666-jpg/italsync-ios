import SwiftUI
import Translation

struct ContentView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var showSplash = true
    @State private var splashScale: CGFloat = 0.86
    @State private var splashOpacity: Double = 0.0

    @State private var showHome = false
    @State private var selectedTab = 0 // 0=实录, 1=AI笔记, 2=AI问答
    @State private var rightPaneTab = 0 // 0=AI笔记, 1=AI问答 (for iPad split)
    @State private var ipadSplitEnabled = true
    @State private var displayMode: DisplayMode = .bilingual
    @State private var showSettings = false
    @State private var showGlossary = false
    @State private var showRenameTitle = false
    @State private var titleDraft = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderDraft = ""

    private let pageBg = Color(red: 0.955, green: 0.96, blue: 0.972)

    private var useSplitLayout: Bool {
        hSizeClass == .regular && ipadSplitEnabled
    }

    var body: some View {
        ZStack {
            // Invisible Picture-in-Picture sample buffer host (auto-floats subtitles when leaving app)
            PiPHostView(pipManager: vm.pipManager)
                .frame(width: 36, height: 14)
                .opacity(0.01)
                .allowsHitTesting(false)

            Group {
                if showHome {
                    HomeDashboardView(
                        onSelectSession: { id in
                            vm.selectSession(id)
                            selectedTab = 0
                            showHome = false
                        },
                        onStartNew: { dir, folderId in
                            vm.createAndSelectSession(direction: dir, folderId: folderId)
                            selectedTab = 0
                            showHome = false
                            vm.startRecording()
                        },
                        onOpenSettings: { showSettings = true }
                    )
                } else {
                    lectureDetailView
                }
            }
            // Attach Apple's native iOS 18 offline TranslationSession loop here
            .translationTask(vm.translationConfig) { session in
                await vm.runNativeTranslationLoop(session: session)
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheetView(whisperManager: vm.whisperManager)
                    .environmentObject(vm)
            }
            .sheet(isPresented: $showGlossary) {
                GlossarySheetView()
                    .environmentObject(vm)
            }
            .alert("修改课程名称", isPresented: $showRenameTitle) {
                TextField("课程名称", text: $titleDraft)
                Button("取消", role: .cancel) {}
                Button("保存") { vm.updateTitle(titleDraft) }
            }
            .alert("新建课程文件夹", isPresented: $showNewFolderAlert) {
                TextField("例如：雕塑课、艺术史、素描", text: $newFolderDraft)
                Button("取消", role: .cancel) { newFolderDraft = "" }
                Button("创建并归类") {
                    if let f = vm.createFolder(name: newFolderDraft) {
                        vm.moveSession(vm.activeSessionId, toFolder: f.id)
                    }
                    newFolderDraft = ""
                }
            }

            if showSplash {
                splashOverlay
                    .transition(.opacity)
                    .zIndex(99)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.78)) {
                splashScale = 1.0
                splashOpacity = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                withAnimation(.easeOut(duration: 0.3)) {
                    showSplash = false
                }
            }
        }
    }

    private var splashOverlay: some View {
        ZStack {
            Color.white.ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(red: 0.38, green: 0.65, blue: 1.0),
                                    Color(red: 0.62, green: 0.84, blue: 1.0),
                                    Color(red: 0.84, green: 0.92, blue: 1.0)
                                ],
                                center: .topTrailing,
                                startRadius: 8,
                                endRadius: 68
                            )
                        )
                        .frame(width: 92, height: 92)
                        .shadow(color: Color.blue.opacity(0.22), radius: 20, y: 8)

                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 36, weight: .medium))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 4) {
                    Text("ItalSync")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(white: 0.12))

                    Text("意大利语课堂实时双语同传")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .scaleEffect(splashScale)
            .opacity(splashOpacity)
        }
    }

    private var lectureDetailView: some View {
        VStack(spacing: 0) {
            topNavigationBar

            if useSplitLayout {
                splitContentArea
            } else {
                singleContentArea
            }
        }
        .background(pageBg.ignoresSafeArea())
    }

    private var topNavigationBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if vm.isRecording { vm.stopRecording() }
                    showHome = true
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color(white: 0.15))
                        .frame(width: 32, height: 32)
                }

                Menu {
                    Section("当前录音归类到文件夹") {
                        Button {
                            vm.moveSession(vm.activeSessionId, toFolder: nil)
                        } label: {
                            Label("未分类", systemImage: vm.activeSession.folderId == nil ? "checkmark" : "folder")
                        }
                        ForEach(vm.folders) { folder in
                            Button {
                                vm.moveSession(vm.activeSessionId, toFolder: folder.id)
                            } label: {
                                Label(
                                    folder.name,
                                    systemImage: vm.activeSession.folderId == folder.id ? "checkmark" : "folder.fill"
                                )
                            }
                        }
                    }
                    Divider()
                    Button {
                        newFolderDraft = ""
                        showNewFolderAlert = true
                    } label: {
                        Label("新建文件夹并移入…", systemImage: "folder.badge.plus")
                    }
                    if !vm.activeSession.segments.isEmpty {
                        Button {
                            let sid = vm.activeSessionId
                            Task { await vm.autoOrganizeSessionAI(sid, force: true) }
                        } label: {
                            Label("AI 智能起名与归类", systemImage: "sparkles")
                        }
                    }
                    Button {
                        titleDraft = vm.activeSession.title
                        showRenameTitle = true
                    } label: {
                        Label("重命名本节课", systemImage: "pencil")
                    }
                } label: {
                    HStack(spacing: 6) {
                        let curFolder = vm.folder(for: vm.activeSession)
                        Image(systemName: curFolder == nil ? "folder" : "folder.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(curFolder == nil ? Color(white: 0.40) : folderAccentColor(curFolder!.colorIndex))
                        Text(curFolder?.name ?? "未分类")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(white: 0.12))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(white: 0.55))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.85))
                    .clipShape(Capsule())
                }

                Spacer()

                if hSizeClass == .regular {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            ipadSplitEnabled.toggle()
                        }
                    } label: {
                        Image(systemName: ipadSplitEnabled ? "rectangle.split.2x1" : "rectangle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Color(white: 0.35))
                            .frame(width: 32, height: 32)
                            .background(Color.white)
                            .clipShape(Circle())
                    }
                }

                if vm.isRecording {
                    PiPToggleButton(pipManager: vm.pipManager)
                }

                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(white: 0.3))
                        .frame(width: 34, height: 34)
                        .background(Color.white)
                        .clipShape(Circle())
                        .shadow(color: Color.black.opacity(0.04), radius: 4, y: 1)
                }

                Button {
                    vm.toggleRecording()
                } label: {
                    Text(vm.isRecording ? "暂停" : "开始")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(vm.isRecording ? Color(red: 0.90, green: 0.26, blue: 0.28) : Color(red: 0.18, green: 0.48, blue: 0.98))
                        .clipShape(Capsule())
                        .shadow(
                            color: (vm.isRecording ? Color.red : Color.blue).opacity(0.22),
                            radius: 6,
                            y: 2
                        )
                }
            }

            if !useSplitLayout {
                HStack(spacing: 6) {
                    tabPill(title: "实时实录", tag: 0)
                    tabPill(title: "AI 笔记", tag: 1)
                    tabPill(title: "AI 问答", tag: 2)
                }
                .padding(3)
                .background(Color.black.opacity(0.05))
                .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(pageBg)
    }

    private func folderAccentColor(_ index: Int) -> Color {
        let palette: [Color] = [
            Color(red: 0.52, green: 0.38, blue: 0.90),
            Color(red: 0.22, green: 0.48, blue: 0.96),
            Color(red: 0.14, green: 0.68, blue: 0.54),
            Color(red: 0.90, green: 0.52, blue: 0.22),
            Color(red: 0.48, green: 0.52, blue: 0.58)
        ]
        return palette[abs(index) % palette.count]
    }

    private func tabPill(title: String, tag: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedTab = tag
            }
        } label: {
            Text(title)
                .font(.system(size: 13, weight: selectedTab == tag ? .semibold : .medium))
                .foregroundStyle(selectedTab == tag ? Color(white: 0.12) : Color(white: 0.48))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(selectedTab == tag ? Color.white : Color.clear)
                .clipShape(Capsule())
                .shadow(color: selectedTab == tag ? Color.black.opacity(0.05) : .clear, radius: 3, y: 1)
        }
    }

    private var splitContentArea: some View {
        HStack(spacing: 0) {
            LiveTranscriptView(
                displayMode: $displayMode,
                onOpenGlossary: { showGlossary = true },
                onOpenSettings: { showSettings = true },
                onQuickAskAI: { prompt in
                    rightPaneTab = 1
                    Task { await vm.askAssistant(prompt) }
                },
                onOpenAIChat: { rightPaneTab = 1 }
            )
            .frame(maxWidth: .infinity)

            Divider()

            VStack(spacing: 0) {
                Picker("右侧面板", selection: $rightPaneTab) {
                    Text("AI 笔记").tag(0)
                    Text("AI 问答").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.white)
                .overlay(alignment: .bottom) { Divider() }

                if rightPaneTab == 0 {
                    NotesView()
                } else {
                    AssistantChatView()
                }
            }
            .frame(width: 380)
            .background(pageBg)
        }
    }

    @ViewBuilder
    private var singleContentArea: some View {
        switch selectedTab {
        case 0:
            LiveTranscriptView(
                displayMode: $displayMode,
                onOpenGlossary: { showGlossary = true },
                onOpenSettings: { showSettings = true },
                onQuickAskAI: { prompt in
                    selectedTab = 2
                    Task { await vm.askAssistant(prompt) }
                },
                onOpenAIChat: { selectedTab = 2 }
            )
        case 1:
            NotesView()
        default:
            AssistantChatView()
        }
    }
}

/// Observes `pipManager.$isPiPActive` directly so the floating-window button icon updates immediately.
private struct PiPToggleButton: View {
    @ObservedObject var pipManager: FloatingSubtitlePiPManager

    var body: some View {
        Button {
            pipManager.togglePiP()
        } label: {
            Image(systemName: pipManager.isPiPActive ? "pip.exit" : "pip.enter")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(pipManager.isPiPActive ? Color.blue : Color(white: 0.3))
                .frame(width: 34, height: 34)
                .background(Color.white)
                .clipShape(Circle())
                .shadow(color: Color.black.opacity(0.04), radius: 4, y: 1)
        }
    }
}
