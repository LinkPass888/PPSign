//  The SideStore refresh: ask Apple for fresh provisioning profiles for
//  the resigned bundle IDs and install them on the device via misagent.
//  No re-signing, no IPA needed; the 7-day expiry resets.

import Foundation
import SideInstallerFFI

/// Expiry dates from the last refresh, per resigned bundle ID — what
/// SideStore keeps in its InstalledApp records, so the library shows the
/// real expiry even unpaired.
enum ProfileExpiryStore {
	private static let _key = "PPSign.profileExpiry"

	static func record(bundleID: String, expiry: Date) {
		var all = UserDefaults.standard.dictionary(forKey: _key) as? [String: Double] ?? [:]
		all[bundleID] = expiry.timeIntervalSince1970
		UserDefaults.standard.set(all, forKey: _key)
	}

	static func expiry(for bundleID: String) -> Date? {
		guard let stamp = (UserDefaults.standard.dictionary(forKey: _key) as? [String: Double])?[bundleID]
		else { return nil }
		return Date(timeIntervalSince1970: stamp)
	}
}

extension RustEngine {
	/// Refreshes the given resigned bundle IDs (team suffix included).
	/// Returns the bundle IDs actually refreshed.
	func refreshProfiles(bundleIDs: [String]) async throws -> [String] {
		guard !bundleIDs.isEmpty else { return [] }
		try await _ensureSession()
		guard let session else {
			throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
		}
		let dir = FileManager.default.temporaryDirectory
			.appendingPathComponent("ppsign-profiles-\(UUID().uuidString)", isDirectory: true)
		defer { try? FileManager.default.removeItem(at: dir) }
		let idsJSON = String(data: try JSONSerialization.data(withJSONObject: bundleIDs), encoding: .utf8) ?? "[]"
		let refreshed: [String] = try await Task.detached(priority: .userInitiated) {
			var json: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_refresh_profiles(session, idsJSON, dir.path, &json, &error)
			if rc == 0, let json {
				let text = String(cString: json)
				si_string_free(json)
				return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String] ?? []
			}
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			throw RustEngineError(message: message)
		}.value
		guard !refreshed.isEmpty else { return [] }
		for bundleID in refreshed {
			let file = dir.appendingPathComponent("\(bundleID).mobileprovision")
			if let data = try? Data(contentsOf: file),
			   let plist = Self._profilePlist(data),
			   let expiry = plist["ExpirationDate"] as? Date {
				ProfileExpiryStore.record(bundleID: bundleID, expiry: expiry)
				FileLogger.log("\(bundleID) new profile expires \(expiry)", category: "refresh")
			}
		}
		try await Task.detached(priority: .userInitiated) {
			try Self._installProfiles(refreshed.map { dir.appendingPathComponent("\($0).mobileprovision") })
		}.value
		// The 7-day expiry just moved; let the widgets show it.
		Task { await WidgetManager.shared.refresh() }
		return refreshed
	}

	/// Signs in silently with the stored account when no session is live
	/// (after relaunch, or from the refresh intent).
	func _ensureSession(log: ((String) -> Void)? = nil) async throws {
		guard let account = AppleAccountStore.selected else {
			throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
		}
		// A live session for a different account must not be reused after
		// switching IDs; drop it so the selected account signs in.
		if session != nil, signedInAccount?.id == account.id {
			log?("Reusing active Apple ID session for \(account.email)")
			return
		}
		if session != nil {
			log?("Switching Apple ID session to \(account.email)...")
			signOut()
		}
		guard let password = AppleAccountStore.password(for: account.email) else {
			throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
		}
		log?("No active session; signing in silently for \(account.email)...")
		_ = try await signIn(
			email: account.email,
			password: password,
			teamID: account.teamID,
			servers: AnisetteServer.bundledDefaults,
			log: log
		)
	}

	private nonisolated static func _installProfiles(_ files: [URL]) throws {
		let heartbeat = HeartbeatManager.shared
		let directProvider = heartbeat.shouldUseDirectLockdown() ? heartbeat.ensureDirectProvider() : nil
		var client: OpaquePointer?
		if let directProvider {
			if let error = misagent_connect(directProvider, &client) {
				defer { idevice_error_free(error) }
				throw IDeviceSwiftError(error)
			}
		} else {
			try heartbeat.connectRSD(tryDirect: false) { misagent_connect_rsd($0, $1, &client) }
		}
		guard let client else { throw RustEngineError(message: "misagent client was null") }
		defer { misagent_client_free(client) }
		for file in files {
			let data = try Data(contentsOf: file)
			let error = data.withUnsafeBytes { bytes in
				misagent_install(
					client,
					bytes.bindMemory(to: UInt8.self).baseAddress,
					data.count
				)
			}
			if let error {
				defer { idevice_error_free(error) }
				throw IDeviceSwiftError(error)
			}
		}
	}
}
