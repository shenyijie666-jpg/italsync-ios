import SwiftUI
import Translation

struct ContentView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var showSplash = true
    @State private var splashScale: CGFloat = 0.82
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

    private var useSplitLayout: Bool {
        hSizeClass == .regular && ipadSplitEnabled
    }

    var body: some View {
        ZStack {
            Group {
                if showHome {
                    HomeDashboardView(
                        onSelectSession: { id in
                            vm.selectSession(id)
                            showHome = false
                        },
                        onStartNew: { dir in
                            vm.createAndSelectSession(direction: dir)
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

            if showSplash {
                splashOverlay
                    .transition(.opacity)
                    .zIndex(99)
            }
        }
        .onAppear {
            withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) {
                splashScale = 1.0
                splashOpacity = 1.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                withAnimation(.easeOut(duration: 0.35)) {
                    showSplash = false
                }
            }
        }
    }

    private var splashOverlay: some View {
        ZStack {
            LinearGradient(
                colors: [Color.white, Color.blue.opacity(0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.blue, Color.indigo],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 84, height: 84)
                        .shadow(color: Color.blue.opacity(0.28), radius: 16, y: 8)

                    Image(systemName: "waveform.and.mic")
                        .font(.system(size: 36, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 4) {
                    Text("ItalSync")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary)

                    Text("意大利语课堂实时双语同传")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .scaleEffect(splashScale)
            .opacity(splashOpacity)
        }
    }

    private var lectureDetailView: some View {
        VStack(spacing: 0) {
            // LecSync Clean White Top Navigation Bar
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        if vm.isRecording { vm.stopRecording() }
                        showHome = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text("首页")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .foregroundStyle(Color.blue)
                    }

                    Spacer()

                    Button {
                        titleDraft = vm.activeSession.title
                        showRenameTitle = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(vm.activeSession.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Image(systemName: "pencil")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        if hSizeClass == .regular {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    ipadSplitEnabled.toggle()
                                }
                            } label: {
                                Label(ipadSplitEnabled ? "双栏" : "单栏", systemImage: ipadSplitEnabled ? "rectangle.split.2x1" : "rectangle")
                                    .font(.system(size: 12, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(ipadSplitEnabled ? Color.blue.opacity(0.12) : Color(.systemGray6))
                                    .foregroundStyle(ipadSplitEnabled ? Color.blue : Color.secondary)
                                    .clipShape(Capsule())
                            }
                        }

                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color(.systemGray))
                                .frame(width: 34, height: 34)
                                .background(Color(.systemGray6))
                                .clipShape(Circle())
                        }
                    }
                }

                if !useSplitLayout {
                    Picker("视图", selection: $selectedTab) {
                        Text("实时实录").tag(0)
                        Text("AI 笔记").tag(1)
                        Text("AI 问答").tag(2)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .background(Color.white)
            .overlay(alignment: .bottom) { Divider() }

            // Main Content Area (iPad Split View vs iPhone Single View)
            if useSplitLayout {
                HStack(spacing: 0) {
                    LiveTranscriptView(
                        displayMode: $displayMode,
                        onOpenGlossary: { showGlossary = true },
                        onOpenSettings: { showSettings = true }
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
                    .background(Color(.systemGroupedBackground))
                }
            } else {
                switch selectedTab {
                case 0:
                    LiveTranscriptView(
                        displayMode: $displayMode,
                        onOpenGlossary: { showGlossary = true },
                        onOpenSettings: { showSettings = true }
                    )
                case 1:
                    NotesView()
                default:
                    AssistantChatView()
                }
            }
        }
        .background(Color.white)
    }
}
