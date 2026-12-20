//
//  RefreshIntent.swift
//  PPSign
//
//  Re-signs every app signed with the user's Apple ID and reinstalls it,
//  resetting the 7-day expiry. Runs in the app process so Shortcuts can
//  trigger it in the background.
//

import Foundation
import AppIntents

@available(iOS 16.0, *)
struct RefreshSelfSignedIntent: AppIntent {
	static var title: LocalizedStringResource = "Refresh Self-Signed Apps"
	static var description = IntentDescription("Re-signs and reinstalls every app signed with your Apple ID, resetting the 7-day expiry.")
	static var openAppWhenRun: Bool = false

	func perform() async throws -> some IntentResult & ProvidesDialog {
		let refreshed = await SelfSignedRefresher.refreshAll()
		if refreshed == 0 {
			return .result(dialog: "No self-signed apps to refresh.")
		}
		return .result(dialog: "Refreshed \(refreshed) app(s).")
	}
}

@available(iOS 16.0, *)
struct PPSignShortcuts: AppShortcutsProvider {
	static var appShortcuts: [AppShortcut] {
		AppShortcut(
			intent: RefreshSelfSignedIntent(),
			phrases: [
				"Refresh self-signed apps in \(.applicationName)",
				"Refresh my apps with \(.applicationName)",
			],
			shortTitle: "Refresh Self-Signed Apps",
			systemImageName: "arrow.clockwise.circle"
		)
	}
}

enum SelfSignedRefresher {
	/// Every self-signed app on the device, refreshed SideStore-style:
	/// fresh provisioning profiles installed via misagent, no re-signing.
	@MainActor
	static func refreshAll() async -> Int {
		let teams = AppleAccountStore.accounts.compactMap(\.teamID)
		guard let apps = try? await RustEngine.shared.sideloadedApps() else { return 0 }
		let ids = apps.filter { app in
			if let team = app.teamID, teams.contains(team) { return true }
			if teams.contains(where: { app.bundleID.hasSuffix("." + $0) }) { return true }
			return SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
		}.map(\.bundleID)
		guard !ids.isEmpty else { return 0 }
		return (try? await RustEngine.shared.refreshProfiles(bundleIDs: ids).count) ?? 0
	}
}
