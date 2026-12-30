import SwiftUI

struct WatchRootView: View {
    @State private var selectedTab: Int = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-muesli-preview-history") ? 1 : 0
        #else
        return 0
        #endif
    }()

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                RecordView()
            }
            .containerBackground(MuesliWatchTheme.backgroundBase.gradient, for: .tabView)
            .tag(0)

            NavigationStack {
                HistoryView()
            }
            .containerBackground(MuesliWatchTheme.backgroundBase.gradient, for: .tabView)
            .tag(1)
        }
        .tabViewStyle(.page)
    }
}
