//
//  TabBarExtras.swift
//  PPSign
//

import SwiftUI

/// Tab bar badge counts. PPSign keeps source updates on the Library tab.
struct TabBadges: DynamicProperty {
	@ObservedObject private var _updates = AppUpdateChecker.shared
	@ObservedObject private var _tweaks = TweakManager.shared
	@AppStorage("Feather.showSourcesUpdateBadge") private var _showsUpdates = true

	@MainActor
	func count(for tab: TabEnum, downloads: DownloadStatus.State) -> Int {
		switch tab {
		case .library: _showsUpdates ? _updates.updateCount : 0
		case .tweaks: _tweaks.defaultInjectCount
		case .downloads: downloads.badge
		case .sources, .settings, .certificates: 0
		}
	}
}

extension View {
	/// Shrinks the tab bar while the page scrolls down (iOS 26+).
	@ViewBuilder
	func collapsesTabBar(_ collapses: Bool) -> some View {
		#if compiler(>=6.2)
		if #available(iOS 26.0, *) { tabBarMinimizeBehavior(collapses ? .onScrollDown : .never) } else { self }
		#else
		self
		#endif
	}
}

extension TabEnum {
	/// A hidden tab opened from a link, shown as a sheet over the current tab.
	@ViewBuilder
	var sheetPage: some View {
		let selection = TabSelectionObserver.shared
		Self.view(for: self)
			.environment(\.managedObjectContext, Storage.shared.context)
			.environmentObject(selection)
			.onAppear { selection.isSheetVisible = true }
			.onDisappear { selection.isSheetVisible = false }
	}
}
