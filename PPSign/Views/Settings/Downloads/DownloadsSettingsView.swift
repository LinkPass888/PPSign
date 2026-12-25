//
//  DownloadsSettingsView.swift
//  PPSign
//
//  Created by Ryuk on 13.10.2025.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct DownloadsSettingsView: View {
	@AppStorage(DownloadDisplay.key) private var _display = DownloadDisplay.floating
	@AppStorage(DownloadBubble.sizeKey) private var _size = DownloadBubble.defaultSize
	@AppStorage(DownloadMenuColor.key) private var _menuColor = DownloadMenuColor.darkGrey
	@AppStorage("Feather.dynamicOverlaySize") private var _fitsMenu = true
	@AppStorage("Feather.backgroundDownloadHeaderStartState") private var _headerState = ConditionalDownloadHeaderView.HeaderState.collapsed
	@AppStorage("Feather.showDownloadHeaderInSourcesTab") private var _showsHeaderInSources = true
	@AppStorage(DownloadManager.keepRecentKey) private var _keepsRecent = true
	@ObservedObject private var _tabs = TabBarPreferences.shared

	private var _hasTab: Bool { !_tabs.isHidden(.downloads) }

	// MARK: Body
	var body: some View {
		NBList(.localized("Downloads")) {
			Section {
				Picker(selection: $_display) {
					ForEach(DownloadDisplay.allCases, id: \.self) { Text($0.title).tag($0) }
				} label: {
					Label(.localized("Show Progress"), systemImage: "eye")
				}
				.settingsAnchor(.localized("Show Progress"))

				switch _display {
				case .floating: _floatingOptions
				case .header: _headerOptions
				case .off: EmptyView()
				}
			} footer: {
				Text(_display.note(hasTab: _hasTab))
			}

			Section {
				Toggle(.localized("Downloads Tab"), systemImage: TabEnum.downloads.icon, isOn: Binding(
					get: { _hasTab },
					set: { _tabs.setHidden(.downloads, !$0) }
				))
				.settingsAnchor(.localized("Downloads Tab"))
			} footer: {
				if let note = _tabs.delayNote {
					Text(note)
				}
			}

			Section {
				Toggle(.localized("Keep Recent Downloads"), systemImage: "clock", isOn: $_keepsRecent)
					.settingsAnchor(.localized("Keep Recent Downloads"))
					.onChange(of: _keepsRecent) { keeps in
						if !keeps { DownloadManager.shared.clearFinished() }
					}
				Button(.localized("Open Downloads"), systemImage: "arrow.up.forward") { DownloadsNavigator.shared.open() }
					.settingsAnchor(.localized("Open Downloads"))
			} footer: {
				Text(.localized("Failed downloads always stay so you can retry them."))
			}
		}
		.animation(.default, value: _display)
	}

	@ViewBuilder
	private var _floatingOptions: some View {
		VStack(spacing: 6) {
			HStack(spacing: 10) {
				Label(.localized("Icon Size"), systemImage: "circle.dashed")
				Spacer()
				if _size != DownloadBubble.defaultSize {
					Button { withAnimation(.smooth) { _size = DownloadBubble.defaultSize } } label: {
						Image(systemName: "arrow.counterclockwise")
							.font(.footnote.weight(.semibold))
							.accessibilityLabel(String.localized("Reset to Default"))
					}
					.buttonStyle(.borderless)
					.transition(.opacity)
				}
				Text(verbatim: "\(Int(_size))")
					.monospacedDigit()
					.foregroundStyle(.secondary)
			}
			Slider(value: Binding(get: { _size }, set: { _size = $0.rounded() }), in: DownloadBubble.sizes)
				.accessibilityLabel(String.localized("Icon Size"))
		}
		.settingsAnchor(.localized("Icon Size"))

		Picker(selection: $_menuColor) {
			ForEach(DownloadMenuColor.allCases, id: \.self) { Text($0.title).tag($0) }
		} label: {
			Label(.localized("Menu Color"), systemImage: "paintbrush")
		}
		.settingsAnchor(.localized("Menu Color"))

		Toggle(.localized("Fit Menu to Downloads"), systemImage: "arrow.up.and.down", isOn: $_fitsMenu)
			.settingsAnchor(.localized("Fit Menu to Downloads"))
	}

	@ViewBuilder
	private var _headerOptions: some View {
		Picker(selection: $_headerState) {
			Text(.localized("Minimized")).tag(ConditionalDownloadHeaderView.HeaderState.minimized)
			Text(.localized("Collapsed")).tag(ConditionalDownloadHeaderView.HeaderState.collapsed)
			Text(.localized("Expanded")).tag(ConditionalDownloadHeaderView.HeaderState.expanded)
		} label: {
			Label(.localized("Starts As"), systemImage: "rectangle.topthird.inset.filled")
		}
		.settingsAnchor(.localized("Starts As"))

		Toggle(.localized("Show in Sources Tab"), systemImage: TabEnum.sources.icon, isOn: $_showsHeaderInSources)
			.settingsAnchor(.localized("Show in Sources Tab"))
	}
}
