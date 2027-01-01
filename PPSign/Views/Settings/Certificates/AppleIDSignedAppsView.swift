//  Apple ID signed sideloaded apps: every app signed with an Apple ID and
//  when it expires, read from the same local records and cached device
//  enumeration the Apple ID widget uses (no network request).

import SwiftUI
import Combine
import NimbleViews

/// One Apple ID signed app, merged from local signed records and the cached
/// device enumeration.
struct AppleIDSignedApp: Identifiable, Equatable {
	let name: String
	let bundleID: String
	let expiration: Date?

	var id: String { bundleID }
}

/// Source of the Apple ID signed app list shared by the widget and the
/// settings page: only what is already on this device.
enum AppleIDSignedAppsStore {
	/// How long an Apple ID provisioning profile lasts.
	private static let _profileLifetime: TimeInterval = 7 * 24 * 3600

	/// Every Apple ID signed app, one per source bundle ID, keeping the latest
	/// expiry and a real name when one is known. Device enumeration adds the
	/// installed apps and their real profile expiry when there is one.
	static func all() -> [AppleIDSignedApp] {
		struct Candidate {
			var name: String
			var bundleID: String
			var expiration: Date?
		}
		let teams = Set(AppleAccountStore.accounts.compactMap(\.teamID))
		let team = AppleAccountStore.selected?.teamID
		var candidates: [String: Candidate] = [:]
		var order: [String] = []

		func add(name: String?, bundleID: String, expiration: Date?) {
			let key = _sourceBundleID(bundleID, teams: teams)
			let display = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			let label = display.isEmpty ? bundleID : display
			if var existing = candidates[key] {
				if existing.name == existing.bundleID, label != bundleID { existing.name = label }
				if let expiration, expiration > (existing.expiration ?? .distantPast) {
					existing.expiration = expiration
				}
				candidates[key] = existing
			} else {
				candidates[key] = Candidate(name: label, bundleID: bundleID, expiration: expiration)
				order.append(key)
			}
		}

		for case let app as Signed in Storage.shared.getAllApps() where app.certificate == nil {
			guard let id = app.identifier else { continue }
			// Apple ID signing installs as `<bundleID>.<TeamID>`.
			let resigned = team.map { id.hasSuffix("." + $0) ? id : id + "." + $0 } ?? id
			var expiration = ProfileExpiryStore.expiry(for: resigned) ?? ProfileExpiryStore.expiry(for: id)
			if expiration == nil, let date = app.date {
				// Never refreshed: 7 days from signing.
				expiration = date.addingTimeInterval(_profileLifetime)
			}
			add(name: app.name, bundleID: resigned, expiration: expiration)
		}

		for app in InstalledAppState.cachedDeviceApps {
			let isAppleID = (app.teamID.map { teams.contains($0) } ?? false)
				|| teams.contains { app.bundleID.hasSuffix("." + $0) }
				|| SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
			guard isAppleID else { continue }
			let expiration = [app.profileExpiry, ProfileExpiryStore.expiry(for: app.bundleID)]
				.compactMap({ $0 }).max()
			add(name: app.name, bundleID: app.bundleID, expiration: expiration)
		}

		return order.compactMap { key in
			candidates[key].map {
				AppleIDSignedApp(name: $0.name, bundleID: $0.bundleID, expiration: $0.expiration)
			}
		}
	}

	/// `<bundleID>.<TeamID>` back to the bundle ID the app was signed from.
	private static func _sourceBundleID(_ bundleID: String, teams: Set<String>) -> String {
		for team in teams where !team.isEmpty && bundleID.hasSuffix("." + team) {
			return String(bundleID.dropLast(team.count + 1))
		}
		return bundleID
	}
}

struct AppleIDSignedAppsView: View {
	@State private var _apps: [AppleIDSignedApp] = []

	private static let _dayHourFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.day, .hour]
		formatter.maximumUnitCount = 2
		return formatter
	}()

	private static let _hourMinuteFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.hour, .minute]
		formatter.maximumUnitCount = 1
		return formatter
	}()

	var body: some View {
		NBList(.localized("Signed Apps")) {
			Section {
				if _apps.isEmpty {
					Text(.localized("No Apple ID signed apps yet."))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				ForEach(_apps) { app in
					VStack(alignment: .leading, spacing: 2) {
						Text(app.name)
							.font(.body.weight(.semibold))
						Text(app.bundleID)
							.font(.footnote)
							.foregroundStyle(.secondary)
							.lineLimit(1)
							.truncationMode(.tail)
						Text(_expiryText(for: app.expiration))
							.font(.footnote)
							.foregroundStyle(.secondary)
					}
				}
			}
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Button {
					_load()
				} label: {
					Image(systemName: "arrow.clockwise")
						.accessibilityLabel(String.localized("Refresh"))
				}
			}
		}
		.onAppear(perform: _load)
		.onReceive(NotificationCenter.default.publisher(for: InstalledAppState.deviceAppsDidChange)) { _ in
			_load()
		}
	}

	private func _load() {
		// Latest expiry first: the soonest expiry and already expired apps sit
		// at the bottom. Apps with no known expiry go last, in a stable order.
		_apps = AppleIDSignedAppsStore.all().sorted { lhs, rhs in
			switch (lhs.expiration, rhs.expiration) {
			case let (l?, r?):
				if l != r { return l > r }
				return lhs.bundleID < rhs.bundleID
			case (_?, nil):
				return true
			case (nil, _?):
				return false
			case (nil, nil):
				return lhs.bundleID < rhs.bundleID
			}
		}
	}

	private func _expiryText(for expiration: Date?) -> String {
		guard let expiration else { return .localized("No expiration time") }
		let dateText = expiration.formatted(date: .abbreviated, time: .shortened)
		let now = Date()
		guard expiration > now else {
			return String.localized("Expired %@", arguments: dateText)
		}
		let interval = expiration.timeIntervalSince(now)
		let raw: String
		if interval >= 86_400 {
			let totalHours = Int(interval / 3_600)
			raw = Self._dayHourFormatter.string(
				from: DateComponents(day: totalHours / 24, hour: totalHours % 24)
			) ?? ""
		} else {
			raw = Self._hourMinuteFormatter.string(from: now, to: expiration) ?? ""
		}
		let remaining = SelfSignedExpiryStyle.spacingCJKUnits(raw)
		return String.localized("Remaining %@ · Expires %@", arguments: remaining, dateText)
	}
}
