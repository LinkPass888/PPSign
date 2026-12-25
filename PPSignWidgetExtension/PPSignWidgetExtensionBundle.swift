//
//  PPSignWidgetExtensionBundle.swift
//  PPSignWidgetExtension
//
//  Created by Ryuk Dev on 10/8/25.
//

import WidgetKit
import SwiftUI

@main
struct PPSignWidgetExtensionBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
        PairingLiveActivityWidget()
        CertificateWidget()
        UpdatesWidget()
        DownloadsWidget()
        OverviewWidget()
    }
}
