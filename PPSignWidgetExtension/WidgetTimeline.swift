//
//  WidgetTimeline.swift
//  PPSignWidgetExtension
//

import SwiftUI
import WidgetKit

struct SnapshotEntry: TimelineEntry {
	let date: Date
	let snapshot: WidgetSnapshot
}

struct SnapshotProvider: TimelineProvider {
	private static var _sample: SnapshotEntry {
		let now = Date()
		let apps: [WidgetSnapshot.AppleID] = [
			.init(name: "PPSign", bundleID: "com.linkpass.ppsign", expiration: now.addingTimeInterval(7 * 86400)),
			.init(name: "Orbiter", bundleID: "com.linkpass.orbiter", expiration: now.addingTimeInterval(5 * 86400)),
			.init(name: "Spotify", bundleID: "com.spotify.client", expiration: now.addingTimeInterval(2 * 86400))
		]
		return SnapshotEntry(
			date: now,
			snapshot: WidgetSnapshot(
				appleID: apps.first,
				appleIDApps: apps,
				updates: ["Orbiter", "Spotify", "YouTube"].map { .init(id: $0, name: $0, version: "2.0") },
				updateCount: 3,
				downloads: [
					.init(id: "1", name: "Orbiter", state: .running, start: now - 40, end: now + 60),
					.init(id: "2", name: "Spotify", state: .finished)
				]
			)
		)
	}

	private static func _entry(at date: Date = .now, _ snapshot: WidgetSnapshot?) -> SnapshotEntry {
		SnapshotEntry(date: date, snapshot: snapshot ?? WidgetSnapshot())
	}

	func placeholder(in context: Context) -> SnapshotEntry { Self._sample }

	func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
		let snapshot = WidgetSnapshot.load()
		completion(snapshot == nil && context.isPreview ? Self._sample : Self._entry(snapshot))
	}

	func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
		let snapshot = WidgetSnapshot.load()
		let midnight = Calendar.current.startOfDay(for: .now)
		let dates = [Date.now] + (1...7).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: midnight) }
		let entries = dates.map { Self._entry(at: $0, snapshot) }
		completion(Timeline(entries: entries, policy: .atEnd))
	}
}

enum WidgetLink {
	static let library = URL(string: "ppsign://library")!
	static let updates = URL(string: "ppsign://updates")!
	static let downloads = URL(string: "ppsign://downloads")!
}

extension View {
	@ViewBuilder
	func widgetSurface() -> some View {
		if #available(iOS 17.0, *) {
			containerBackground(for: .widget) { Color(.systemBackground) }
		} else {
			modifier(_LegacyMargins())
		}
	}

	func widgetTile() -> some View {
		padding(.horizontal, 12)
			.frame(maxWidth: .infinity, maxHeight: .infinity)
			.background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
	}
}

/// iOS 16 leaves margins to the widget, Lock Screen ones have no room for any
private struct _LegacyMargins: ViewModifier {
	@Environment(\.widgetFamily) private var _family

	func body(content: Content) -> some View {
		switch _family {
		case .accessoryCircular, .accessoryRectangular, .accessoryInline: content
		default: content.padding()
		}
	}
}
