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
import UserNotifications
import NimbleExtensions

@available(iOS 16.0, *)
struct RefreshSelfSignedIntent: AppIntent {
	static var title: LocalizedStringResource = "Refresh Self-Signed Apps"
	static var description = IntentDescription("Re-signs and reinstalls every app signed with your Apple ID, resetting the 7-day expiry.")
	static var openAppWhenRun: Bool = false

	func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
		let message: String
		do {
			let refreshed = try await SelfSignedRefresher.refreshAll()
			message = refreshed == 0
				? .localized("No self-signed apps to refresh.")
				: .localized("Refreshed %lld app(s).", arguments: refreshed)
		} catch {
			message = .localized("Refresh failed: %@", arguments: error.localizedDescription)
		}
		// Automations don't show the dialog; a notification does.
		_ = try? await UNUserNotificationCenter.current()
			.requestAuthorization(options: [.alert, .sound])
		let content = UNMutableNotificationContent()
		content.title = "PPSign"
		content.body = message
		content.sound = .default
		guard content.applyCategory(.refresh) else {
			return .result(value: message, dialog: IntentDialog(stringLiteral: message))
		}
		try? await UNUserNotificationCenter.current().add(
			UNNotificationRequest(identifier: "ppsign.refresh", content: content, trigger: nil)
		)
		return .result(value: message, dialog: IntentDialog(stringLiteral: message))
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
	static func refreshAll() async throws -> Int {
		let teams = AppleAccountStore.accounts.compactMap(\.teamID)
		let apps = try await RustEngine.shared.sideloadedApps()
		let ids = apps.filter { app in
			if let team = app.teamID, teams.contains(team) { return true }
			if teams.contains(where: { app.bundleID.hasSuffix("." + $0) }) { return true }
			return SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
		}.map(\.bundleID)
		guard !ids.isEmpty else { return 0 }
		return try await RustEngine.shared.refreshProfiles(bundleIDs: ids).count
	}
}
