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
		// A new kind: WidgetKit and SpringBoard cache a widget's gallery title
		// and subtitle by kind, so the old "certificate" kind kept showing the
		// retired 「证书」 wording after the rename. Widgets already placed under
		// the old kind stop updating and have to be added again.
		StaticConfiguration(kind: "appleID", provider: SnapshotProvider()) { entry in
			AppleIDWidgetView(entry: entry)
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
		self.init(appleID: entry.snapshot.appleID, date: entry.date)
	}

	init(appleID: WidgetSnapshot.AppleID?, date: Date) {
		self.appleID = appleID
		guard let appleID else {
			days = 0
			isExpired = false
			return
		}
		let interval = appleID.expiration.timeIntervalSince(date)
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
	let entry: SnapshotEntry
	@Environment(\.widgetFamily) private var _family

	private var _status: AppleIDStatus { AppleIDStatus(entry) }

	/// Every Apple ID app, soonest expiry first. A snapshot saved before the
	/// list existed only carries the single `appleID`.
	private var _statuses: [AppleIDStatus] {
		let snapshot = entry.snapshot
		let apps = snapshot.appleIDApps.isEmpty ? (snapshot.appleID.map { [$0] } ?? []) : snapshot.appleIDApps
		return apps.map { AppleIDStatus(appleID: $0, date: entry.date) }
	}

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
		Text(_status.title)
			.font(.footnote.weight(.semibold))
			.foregroundStyle(_status.isExpired ? AnyShapeStyle(_status.tint) : AnyShapeStyle(.secondary))
			.lineLimit(1)
			.minimumScaleFactor(0.8)
	}

	private var _small: some View {
		VStack(spacing: 10) {
			AppleIDRing(status: _status)
			_title
		}
	}

	private var _medium: some View {
		VStack(alignment: .leading, spacing: 5) {
			_mediumHeader
			if _statuses.isEmpty {
				_empty
			} else {
				_mediumRows
			}
		}
	}

	private var _mediumHeader: some View {
		HStack(spacing: 5) {
			Image(systemName: "person.crop.circle.fill")
				.font(.caption)
				.foregroundStyle(.secondary)
			Text("Apple ID")
				.font(.footnote.weight(.semibold))
				.foregroundStyle(.secondary)
				.lineLimit(1)
				.minimumScaleFactor(0.8)
			Spacer(minLength: 4)
			if _statuses.count > 3 {
				Text(verbatim: "+\(_statuses.count - 3)")
					.font(.caption.weight(.semibold))
					.foregroundStyle(.secondary)
					.monospacedDigit()
			}
		}
	}

	private var _mediumRows: some View {
		let statuses = _statuses
		return VStack(alignment: .leading, spacing: statuses.count >= 3 ? 4 : 12) {
			ForEach(Array(statuses.prefix(3)).indices, id: \.self) { index in
				AppleIDRow(status: statuses[index])
			}
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
	}

	private var _empty: some View {
		VStack(alignment: .leading, spacing: 3) {
			Text("No Apple ID Apps").font(.headline)
			Text("Open PPSign to update this widget.")
				.font(.subheadline)
				.foregroundStyle(.secondary)
		}
		.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
	}

	private var _circular: some View {
		Gauge(value: _status.fraction) {
			Image(systemName: "person.crop.circle")
		} currentValueLabel: {
			if _status.isExpired {
				Image(systemName: "xmark")
			} else {
				Text(verbatim: _status.appleID == nil ? "–" : "\(_status.days)")
			}
		}
		.gaugeStyle(.accessoryCircularCapacity)
	}

	private var _rectangular: some View {
		VStack(alignment: .leading, spacing: 1) {
			Label("Apple ID", systemImage: "person.crop.circle.fill").font(.headline).widgetAccentable()
			if let appleID = _status.appleID {
				Text(appleID.name).lineLimit(1)
				HStack(spacing: 4) {
					Text(_status.title)
					if !_status.isExpired { Text(verbatim: "\(_status.days)").monospacedDigit().fontWeight(.semibold) }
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
			if _status.isExpired || _status.appleID == nil {
				Text(_status.title)
			} else {
				Text(_status.title) + Text(verbatim: ": \(_status.days)")
			}
		} icon: {
			Image(systemName: "person.crop.circle")
		}
	}
}

/// One line of the medium widget: a small day ring, the app name and expiry
/// date, and the days left (or Expired) in the same colour as the ring.
private struct AppleIDRow: View {
	let status: AppleIDStatus

	var body: some View {
		HStack(spacing: 9) {
			AppleIDMiniRing(status: status)
			if let appleID = status.appleID {
				VStack(alignment: .leading, spacing: 0) {
					Text(appleID.name)
						.font(.caption.weight(.semibold))
						.lineLimit(1)
						.truncationMode(.tail)
					Text(appleID.expiration, format: .dateTime.month(.abbreviated).day())
						.font(.caption2)
						.foregroundStyle(.secondary)
						.lineLimit(1)
				}
			}
			Spacer(minLength: 6)
			if status.appleID != nil {
				_daysLeft
			}
		}
	}

	@ViewBuilder
	private var _daysLeft: some View {
		if status.isExpired {
			Text("Expired")
				.font(.caption.weight(.semibold))
				.foregroundStyle(status.tint)
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		} else if status.days == 1 {
			Text("1 Day")
				.font(.caption.weight(.semibold))
				.foregroundStyle(status.tint)
				.monospacedDigit()
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		} else {
			Text("\(status.days) Days")
				.font(.caption.weight(.semibold))
				.foregroundStyle(status.tint)
				.monospacedDigit()
				.lineLimit(1)
				.minimumScaleFactor(0.8)
		}
	}
}

private struct AppleIDMiniRing: View {
	let status: AppleIDStatus

	var body: some View {
		ZStack {
			Circle().stroke(status.tint.opacity(0.22), lineWidth: 3)
			if status.fraction > 0 {
				Circle()
					.trim(from: 0, to: status.fraction)
					.stroke(status.tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
					.rotationEffect(.degrees(-90))
					.widgetAccentable()
			}
			if status.isExpired {
				Image(systemName: "xmark")
					.font(.system(size: 9, weight: .bold))
					.foregroundStyle(status.tint)
			} else {
				Text(verbatim: "\(status.days)")
					.font(.system(size: 11, weight: .bold, design: .rounded))
					.monospacedDigit()
					.foregroundStyle(status.tint)
					.minimumScaleFactor(0.6)
					.lineLimit(1)
					.padding(.horizontal, 3)
			}
		}
		.frame(width: 26, height: 26)
	}
}
