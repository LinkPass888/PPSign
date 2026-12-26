import WidgetKit
import SwiftUI

@main
struct PPSignWidgetExtensionBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
        PairingLiveActivityWidget()
        AppleIDWidget()
        UpdatesWidget()
        DownloadsWidget()
        OverviewWidget()
    }
}
