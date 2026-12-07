import SwiftUI

@main
struct ItalSyncApp: App {
    @StateObject private var vm = LectureViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(vm)
                .preferredColorScheme(.light)
        }
    }
}
