import SwiftUI

struct WatchRootView: View {
    var body: some View {
        TabView {
            NavigationStack {
                RecordView()
            }
            .containerBackground(MuesliWatchTheme.backgroundBase.gradient, for: .tabView)

            NavigationStack {
                HistoryView()
            }
            .containerBackground(MuesliWatchTheme.backgroundBase.gradient, for: .tabView)
        }
        .tabViewStyle(.page)
    }
}
