import SwiftUI

@main
struct MuesliWatchApp: App {
    @StateObject private var coordinator = WatchCaptureCoordinator()

    var body: some Scene {
        WindowGroup {
            WatchRootView()
                .environmentObject(coordinator)
                .background(MuesliWatchTheme.backgroundBase)
        }
        .backgroundTask(.watchConnectivity) {
            await coordinator.handleWatchConnectivityBackgroundTask()
        }
    }
}
