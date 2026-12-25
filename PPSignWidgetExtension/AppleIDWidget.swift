//
//  AppleIDWidget.swift
//  PPSignWidgetExtension
//

import SwiftUI
import WidgetKit

struct AppleIDWidget: Widget {
	private var _families: [WidgetFamily] {
		[.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline]
	}

	var body: some WidgetConfiguration {
		// Same kind as the old certificate widget, so a widget already on a
		// Home Screen turns into this one instead of disappearing.
		StaticConfiguration(kind: "certificate", provider: SnapshotProvider()) { entry in
			AppleIDWidgetView(status: AppleIDStatus(entry))
				.widgetSurface()
				.widgetURL(WidgetLink.library)
		}
		.configurationDisplayName("Apple ID")
		.description("Days left on your Apple ID signed apps.")
		.supportedFamilies(_families)
	}
}

struct AppleIDStatus {
	let appleID: WidgetSnapshot.AppleID?
	let days: Int
	let isExpired: Bool

	init(_ entry: SnapshotEntry) {
		let appleID = entry.snapshot.appleID
		self.appleID = appleID
		guard let appleID else {
			days = 0
			isExpired = false
			return
		}
		let interval = appleID.expiration.timeIntervalSince(entry.date)
		isExpired = interval <= 0
		// Same whole-day rounding as the library's expiry capsule: the interval
		// rounded to the nearest day, and under a day or passed reads 0.
		days = interval >= 86_400 ? Int((interval / 86_400).rounded()) : 0
	}

	// Apple ID profiles last 7 days.
	var fraction: Double {
		guard appleID != nil, !isExpired else { return 0 }
		return min(1, max(0, Double(days) / 7))
	}

	/// SideStore's PillButton colors, the same the library uses for Apple ID
	/// expiry: 6+ green, 4-5 yellow, 2-3 orange, under 2 days and expired red.
	var tint: Color {
		guard appleID != nil else { return .secondary }
		if isExpired { return Self._red }
		switch days {
		case 6...: return Color(red: 0.204, green: 0.78, blue: 0.349)
		case 4...5: return Color(red: 1.0, green: 0.8, blue: 0.0)
		case 2...3: return Color(red: 1.0, green: 0.584, blue: 0.0)
		default: return Self._red
		}
	}

	private static let _red = Color(red: 1.0, green: 0.231, blue: 0.188)

	var title: LocalizedStringKey {
		guard appleID != nil else { return "No Apple ID Apps" }
		return isExpired ? "Expired" : "Days Left"
	}
}

struct AppleIDRing: View {
	let status: AppleIDStatus

	var body: some View {
		ZStack {
			Circle().stroke(status.tint.opacity(0.2), lineWidth: 9)
			if status.fraction > 0 {
				Circle()
					.trim(from: 0, to: status.fraction)
					.stroke(status.tint, style: StrokeStyle(lineWidth: 9, lineCap: .round))
					.rotationEffect(.degrees(-90))
					.widgetAccentable()
			}
			if status.isExpired {
				Image(systemName: "xmark").font(.system(size: 24, weight: .bold)).foregroundStyle(status.tint)
			} else {
				Text(verbatim: status.appleID == nil ? "–" : "\(status.days)")
					.font(.system(size: 30, weight: .bold, design: .rounded))
					.minimumScaleFactor(0.5)
					.lineLimit(1)
					.padding(.horizontal, 8)
			}
		}
		.padding(4.5)
	}
}

private struct AppleIDWidgetView: View {
	let status: AppleIDStatus
	@Environment(\.widgetFamily) private var _family

	var body: some View {
		switch _family {
		case .accessoryCircular: _circular
		case .accessoryRectangular: _rectangular
		case .accessoryInline: _inline
		case .systemMedium: _medium
		default: _small
		}
	}

	private var _title: some View {
		Text(status.title)
			.font(.footnote.weight(.semibold))
			.foregroundStyle(status.isExpired ? AnyShapeStyle(status.tint) : AnyShapeStyle(.secondary))
			.lineLimit(1)
			.minimumScaleFactor(0.8)
	}

	private var _small: some View {
		VStack(spacing: 10) {
			AppleIDRing(status: status)
			_title
		}
	}

	private var _medium: some View {
		HStack(spacing: 20) {
			AppleIDRing(status: status).aspectRatio(1, contentMode: .fit)
			VStack(alignment: .leading, spacing: 4) {
				if let appleID = status.appleID {
					_title
					Text(appleID.name)
						.font(.headline)
						.lineLimit(2)
					Text(appleID.expiration, format: .dateTime.day().month().year())
						.font(.subheadline)
						.foregroundStyle(.secondary)
				} else {
					Text("No Apple ID Apps").font(.headline)
					Text("Open PPSign to update this widget.")
						.font(.subheadline)
						.foregroundStyle(.secondary)
				}
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
	}

	private var _circular: some View {
		Gauge(value: status.fraction) {
			Image(systemName: "person.crop.circle")
		} currentValueLabel: {
			if status.isExpired {
				Image(systemName: "xmark")
			} else {
				Text(verbatim: status.appleID == nil ? "–" : "\(status.days)")
			}
		}
		.gaugeStyle(.accessoryCircularCapacity)
	}

	private var _rectangular: some View {
		VStack(alignment: .leading, spacing: 1) {
			Label("Apple ID", systemImage: "person.crop.circle.fill").font(.headline).widgetAccentable()
			if let appleID = status.appleID {
				Text(appleID.name).lineLimit(1)
				HStack(spacing: 4) {
					Text(status.title)
					if !status.isExpired { Text(verbatim: "\(status.days)").monospacedDigit().fontWeight(.semibold) }
				}
				.foregroundStyle(.secondary)
			} else {
				Text("No Apple ID Apps")
			}
		}
		.frame(maxWidth: .infinity, alignment: .leading)
	}

	private var _inline: some View {
		Label {
			if status.isExpired || status.appleID == nil {
				Text(status.title)
			} else {
				Text(status.title) + Text(verbatim: ": \(status.days)")
			}
		} icon: {
			Image(systemName: "person.crop.circle")
		}
	}
}
