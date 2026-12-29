import SwiftUI

struct WatchRootView: View {
    var body: some View {
        TabView {
            RecordView()
            HistoryView()
        }
        .background(MuesliWatchTheme.backgroundBase.ignoresSafeArea())
    }
}
