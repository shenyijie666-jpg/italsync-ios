import SwiftUI

struct LiveTranscriptView: View {
    @EnvironmentObject var vm: LectureViewModel
    @Binding var displayMode: DisplayMode
    let onOpenGlossary: () -> Void
    let onOpenSettings: () -> Void

    @State private var onlyBookmarked = false
    @State private var renamingSpeakerId: Int? = nil
    @State private var speakerNameDraft = ""
    @State private var isAtBottom = true

    private let speakerColors: [Color] = [.blue, .green, .purple, .orange, .pink]

    private var visibleSegments: [TranscriptSegment] {
        onlyBookmarked ? vm.activeSession.segments.filter(\.bookmarked) : vm.activeSession.segments
    }

    private var origFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 13 : (vm.settings.fontSizeLevel == 2 ? 17 : 15)
    }

    private var transFontSize: CGFloat {
        vm.settings.fontSizeLevel == 0 ? 15 : (vm.settings.fontSizeLevel == 2 ? 21 : 18)
    }

    var body: some View {
        VStack(spacing: 0) {
            // LecSync Compact Sub-Toolbar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button {
                        vm.toggleDirection()
                    } label: {
                        Label(vm.activeSession.direction.label, systemImage: "globe")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.1))
                            .foregroundStyle(Color.blue)
                            .clipShape(Capsule())
                    }

                    Button {
                        onOpenGlossary()
                    } label: {
                        Label(vm.activeGlossary?.name ?? "离线词包", systemImage: "book.closed.fill")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.systemGray6))
                            .foregroundStyle(Color.primary)
                            .clipShape(Capsule())
                    }

                    if !vm.activeSession.segments.isEmpty {
                        Button {
                            Task { await vm.assignSpeakersAI() }
                        } label: {
                            Label(vm.isAssigningSpeakers ? "分析中…" : "区分发言人", systemImage: "person.2.fill")
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.purple.opacity(0.1))
                                .foregroundStyle(Color.purple)
                                .clipShape(Capsule())
                        }
                        .disabled(vm.isAssigningSpeakers)
                    }

                    Button {
                        onlyBookmarked.toggle()
                    } label: {
                        Image(systemName: onlyBookmarked ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 12))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(onlyBookmarked ? Color.orange.opacity(0.15) : Color(.systemGray6))
                            .foregroundStyle(onlyBookmarked ? Color.orange : Color.secondary)
                            .clipShape(Capsule())
                    }

                    Button {
                        let all = DisplayMode.allCases
                        if let idx = all.firstIndex(of: displayMode) {
                            displayMode = all[(idx + 1) % all.count]
                        }
                    } label: {
                        Text(displayMode.rawValue)
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.systemGray6))
                            .foregroundStyle(Color.primary)
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(Color.white)
            .overlay(alignment: .bottom) { Divider() }

            if let err = vm.errorBanner {
                HStack(alignment: .top, spacing: 8) {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                    Spacer()
                    Button("
