//
//  PairingLiveActivityWidget.swift
//  RyukSignWidgetExtension
//
//  Draws the pairing Live Activity, modeled on SideInstaller by
//  FrizzleM.
//

import ActivityKit
import WidgetKit
import SwiftUI

struct PairingLiveActivityWidget: Widget {
	var body: some WidgetConfiguration {
		ActivityConfiguration(for: PairingActivityAttributes.self) { context in
			HStack(spacing: 12) {
				Image(systemName: _icon(context.state.stage))
					.font(.title2)
					.foregroundStyle(.green)
				VStack(alignment: .leading, spacing: 2) {
					Text(context.state.title)
						.font(.headline)
					Text(context.state.detail)
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				Spacer()
				if case .code(let code) = context.state.stage {
					Text(code)
						.font(.title.monospaced().weight(.bold))
				}
			}
			.padding()
		} dynamicIsland: { context in
			DynamicIsland {
				DynamicIslandExpandedRegion(.leading) {
					Image(systemName: _icon(context.state.stage))
						.foregroundStyle(.green)
				}
				DynamicIslandExpandedRegion(.center) {
					VStack(spacing: 2) {
						Text(context.state.title)
							.font(.headline)
						Text(context.state.detail)
							.font(.caption)
							.foregroundStyle(.secondary)
							.multilineTextAlignment(.center)
					}
				}
				DynamicIslandExpandedRegion(.trailing) {
					if case .code(let code) = context.state.stage {
						Text(code)
							.font(.title2.monospaced().weight(.bold))
					}
				}
			} compactLeading: {
				Image(systemName: _icon(context.state.stage))
					.foregroundStyle(.green)
			} compactTrailing: {
				if case .code(let code) = context.state.stage {
					Text(code)
						.font(.caption.monospaced().weight(.bold))
				}
			} minimal: {
				Image(systemName: _icon(context.state.stage))
					.foregroundStyle(.green)
			}
		}
	}

	private func _icon(_ stage: PairingActivityAttributes.ContentState.Stage) -> String {
		switch stage {
		case .waiting: "link.badge.plus"
		case .code: "number.circle.fill"
		case .paired: "checkmark.circle.fill"
		}
	}
}
