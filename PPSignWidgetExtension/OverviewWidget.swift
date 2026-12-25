//
//  OverviewWidget.swift
//  PPSignWidgetExtension
//

import SwiftUI
import WidgetKit

struct OverviewWidget: Widget {
	var body: some WidgetConfiguration {
		StaticConfiguration(kind: "overview", provider: SnapshotProvider()) { entry in
			OverviewWidgetView(entry: entry).widgetSurface()
		}
		.configurationDisplayName("Overview")
		.description("Apple ID, app updates and downloads in one place.")
		.supportedFamilies([.systemMedium])
	}
}

private struct OverviewWidgetView: View {
	let entry: SnapshotEntry

	private var _status: AppleIDStatus { AppleIDStatus(entry) }
	private var _activeDownloads: Int { entry.snapshot.downloads.filter(\.isActive).count }

	var body: some View {
		HStack(spacing: 16) {
			Link(destination: WidgetLink.library) {
				VStack(spacing: 8) {
					AppleIDRing(status: _status).aspectRatio(1, contentMode: .fit)
					Text(_status.title)
						.font(.caption.weight(.semibold))
						.foregroundStyle(.secondary)
						.lineLimit(1)
						.minimumScaleFactor(0.6)
				}
			}
			VStack(spacing: 8) {
				Link(destination: WidgetLink.updates) {
					_tile("App Updates") {
						Text(verbatim: "\(entry.snapshot.updateCount)")
							.font(.system(size: 20, weight: .bold, design: .rounded))
							.widgetAccentable()
					}
				}
				Link(destination: WidgetLink.downloads) {
					_tile("Downloads") {
						Text(verbatim: "\(_activeDownloads)")
							.font(.system(size: 20, weight: .bold, design: .rounded))
							.widgetAccentable()
					}
				}
			}
		}
	}

	private func _tile<Value: View>(_ title: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
		HStack {
			Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
			Spacer(minLength: 8)
			value()
		}
		.widgetTile()
	}
}
