//  Shared classification and expiry helpers for Apple ID sideloaded apps:
//  the Library, Sideloaded detail, JIT/refresh filters and widget all use
//  these so the same app gets the same answer everywhere.

import Foundation

enum AppleIDSideloadedResolver {
	/// How long a free Apple ID provisioning profile lasts.
	static let profileLifetime: TimeInterval = 7 * 24 * 3600

	/// Team IDs of every Apple ID saved on this device.
	static var knownTeamIDs: Set<String> {
		Set(AppleAccountStore.accounts.compactMap(\.teamID).filter { !$0.isEmpty })
	}

	/// Every Signed record in the local library.
	static func localSignedApps() -> [Signed] {
		Storage.shared.getAllApps().compactMap { $0 as? Signed }
	}

	/// Whether a device-enumerated app was signed with the user's Apple ID:
	/// a known team ID, the `<bundleID>.<TeamID>` suffix Apple ID signing
	/// installs under, a recorded Apple ID signing choice, or a local Signed
	/// record without a certificate. An app carrying another team's ID is a
	/// certificate-signed copy and stays out even if a record matches.
	static func isAppleIDSigned(
		_ app: RustEngine.SideloadedApp,
		signedApps: [Signed]? = nil
	) -> Bool {
		let teams = knownTeamIDs
		if let team = app.teamID, teams.contains(team) { return true }
		if teams.contains(where: { app.bundleID.hasSuffix("." + $0) }) { return true }
		if SigningIdentityStore.isInstalledWithTeamSuffix(app.bundleID, in: [app]) { return true }
		if let team = app.teamID, !team.isEmpty, !teams.isEmpty, !teams.contains(team) {
			return false
		}
		if SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true { return true }
		let locals = signedApps ?? localSignedApps()
		return locals.contains { signed in
			guard signed.certificate == nil, let id = signed.identifier else { return false }
			return app.bundleID == id
		}
	}

	/// Whether a local library record was signed with an Apple ID (no certificate).
	static func isAppleIDSigned(_ app: Signed) -> Bool {
		app.certificate == nil
	}

	/// Whether the app behind a Sideloaded detail screen is Apple ID signed.
	static func isAppleIDSigned(
		deviceApp: RustEngine.SideloadedApp?,
		localApp: Signed?,
		signedApps: [Signed]? = nil
	) -> Bool {
		if let deviceApp { return isAppleIDSigned(deviceApp, signedApps: signedApps) }
		if let localApp { return isAppleIDSigned(localApp) }
		return false
	}

	/// Filters a device-enumerated app list down to Apple ID signed apps.
	static func appleIDApps(
		_ apps: [RustEngine.SideloadedApp],
		signedApps: [Signed]? = nil
	) -> [RustEngine.SideloadedApp] {
		let locals = signedApps ?? localSignedApps()
		return apps.filter { isAppleIDSigned($0, signedApps: locals) }
	}

	/// `<bundleID>.<TeamID>` that Apple ID signing installs as, adding the
	/// suffix when the identifier doesn't already carry the selected team's.
	static func resignedBundleID(
		_ identifier: String,
		teamID: String? = AppleAccountStore.selected?.teamID
	) -> String {
		guard let teamID, !teamID.isEmpty else { return identifier }
		return identifier.hasSuffix("." + teamID) ? identifier : identifier + "." + teamID
	}

	/// When a Signed library record's profile expires: the certificate's
	/// expiry, otherwise (for an Apple ID record) the last refreshed profile
	/// or 7 days from signing.
	static func expiry(for app: Signed) -> Date? {
		if let expiry = Storage.shared.getCertificate(from: app)?.expiration {
			return expiry
		}
		guard app.certificate == nil, let id = app.identifier else { return nil }
		let resigned = resignedBundleID(id)
		if let expiry = ProfileExpiryStore.expiry(for: resigned) ?? ProfileExpiryStore.expiry(for: id) {
			return expiry
		}
		if let date = app.date {
			return date.addingTimeInterval(profileLifetime)
		}
		return nil
	}

	/// When a device-enumerated app's profile expires: its reported profile
	/// expiry or the last refreshed one, whichever is later.
	static func expiry(for app: RustEngine.SideloadedApp) -> Date? {
		[app.profileExpiry, ProfileExpiryStore.expiry(for: app.bundleID)]
			.compactMap { $0 }
			.max()
	}

	/// Remaining-time label for a future expiry: days+hours when a day or
	/// more remains, hours+minutes under a day, with CJK digit spacing.
	/// nil once expired (or the date isn't in the future).
	static func remainingText(until expiry: Date, now: Date = Date()) -> String? {
		guard expiry > now else { return nil }
		let interval = expiry.timeIntervalSince(now)
		let raw: String
		if interval >= 86_400 {
			let totalHours = Int(interval / 3_600)
			raw = _dayHourFormatter.string(
				from: DateComponents(day: totalHours / 24, hour: totalHours % 24)
			) ?? ""
		} else {
			raw = _hourMinuteFormatter.string(from: now, to: expiry) ?? ""
		}
		return SelfSignedExpiryStyle.spacingCJKUnits(raw)
	}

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
}
