import SwiftUI

@main
struct MuesliWatchHarnessApp: App {
    @StateObject private var coordinator = WatchImportCoordinator()

    var body: some Scene {
        WindowGroup {
            HarnessRootView()
                .environmentObject(coordinator)
        }
    }
}
