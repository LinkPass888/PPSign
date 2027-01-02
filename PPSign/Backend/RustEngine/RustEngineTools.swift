//  Tools backed by the Rust engine: development certificates and App ID
//  capabilities (si_cert_* / si_appid_* from SideInstaller by FrizzleM).

import Foundation
import SideInstallerFFI

/// What signing an app with the Apple ID would cost in App IDs, from
/// `si_appid_quota` (lists the team's App IDs; registers nothing).
struct AppIDQuota: Equatable {
	/// Bundle IDs (team suffix included) that signing would register.
	let newIDs: [String]
	/// How many more App IDs Apple says the team can register now; nil when unknown.
	let available: Int?
	/// The team's App ID limit; nil when Apple doesn't say.
	let max: Int?
	/// When the team's soonest App ID expires, freeing its slot.
	let nextExpiry: Date?
}

/// When to show the App ID consumption confirmation before Apple ID signing.
enum AppIDQuotaPromptMode: String, CaseIterable, Identifiable {
	case always
	case nonzero
	case off

	static let storageKey = "PPSign.appIDQuotaPromptMode"

	var id: String { rawValue }

	static var current: AppIDQuotaPromptMode {
		guard let raw = UserDefaults.standard.string(forKey: storageKey),
		      let mode = AppIDQuotaPromptMode(rawValue: raw)
		else { return .always }
		return mode
	}

	func shouldShow(cost: Int) -> Bool {
		switch self {
		case .always: return true
		case .nonzero: return cost > 0
		case .off: return false
		}
	}
}

extension RustEngine {
	struct DevCertificate: Identifiable, Equatable {
		let name: String
		let serialNumber: String
		let machineName: String?
		let certificateID: String?
		let status: String?
		let expiration: Date?
		let isSigning: Bool
		var id: String { serialNumber }
	}

	struct AppIDEntry: Identifiable, Equatable {
		let appIDID: String
		let identifier: String
		let name: String
		var enabledFeatures: [String] = []
		var expirationDate: Date? = nil
		var id: String { appIDID }
	}

	/// Opens (or reuses) the certificate session for the selected account,
	/// signing in with the saved password. 2FA/team prompts publish through
	/// the same properties as sign-in.
	func certSession() async throws -> OpaquePointer {
		if let existing = _certSession, _certSessionAccountID == AppleAccountStore.selected?.id {
			return existing
		}
		guard let account = AppleAccountStore.selected,
			  let password = AppleAccountStore.password(for: account.email) else {
			throw RustEngineError(message: .localized("Add an Apple ID first"))
		}
		let bridge = self.bridge

		let storage = Self.storageDirectory.path
		let anisette = AnisetteSettings.url
		let context = Unmanaged.passUnretained(bridge).toOpaque()
		let result: Result<OpaquePointer, Error> = await Task.detached(priority: .userInitiated) {
			var session: OpaquePointer?
			var summary: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_cert_signin(
				account.email, password, anisette, "PPSign", storage,
				account.teamID ?? "",
				{ ctx, requestJSON, outBuf, bufLen in
					guard let ctx, let requestJSON, let outBuf else { return 0 }
					let bridge = Unmanaged<SignInPromptBridge>.fromOpaque(ctx).takeUnretainedValue()
					let json = String(cString: requestJSON)
					let answer = bridge.ask { RustEngine.shared._presentTwoFactor(json) }
					guard let answer else { return 0 }
					answer.withCString { src in
						strncpy(outBuf, src, bufLen - 1)
						outBuf[bufLen - 1] = 0
					}
					return 1
				},
				{ ctx, teamsJSON, outBuf, bufLen in
					guard let ctx, let teamsJSON, let outBuf else { return 0 }
					let bridge = Unmanaged<SignInPromptBridge>.fromOpaque(ctx).takeUnretainedValue()
					let json = String(cString: teamsJSON)
					let answer = bridge.ask { RustEngine.shared._presentTeams(json) }
					guard let answer else { return 0 }
					answer.withCString { src in
						strncpy(outBuf, src, bufLen - 1)
						outBuf[bufLen - 1] = 0
					}
					return 1
				},
				context, &session, &summary, &error
			)
			if let summary { si_string_free(summary) }
			if rc == 0, let session { return .success(session) }
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value

		let session = try result.get()
		if let old = _certSession { si_cert_session_free(old) }
		_certSession = session
		_certSessionAccountID = account.id
		return session
	}

	func devCertificates() async throws -> [DevCertificate] {
		let session = try await certSession()
		let json = try await Self._jsonCall { out, error in
			si_cert_list(session, out, error)
		}
		let array = json as? [[String: Any]] ?? []
		return array.map { entry in
			DevCertificate(
				name: entry["name"] as? String ?? "",
				serialNumber: entry["serial_number"] as? String ?? "",
				machineName: entry["machine_name"] as? String,
				certificateID: entry["certificate_id"] as? String,
				status: entry["status"] as? String,
				expiration: Self._date(entry["expiration"]),
				isSigning: entry["signing"] as? Bool ?? false
			)
		}
	}

	func revokeCertificate(serialNumber: String) async throws {
		let session = try await certSession()
		try await Self._voidCall { error in
			si_cert_revoke(session, serialNumber, error)
		}
	}

	/// Imports a .p12 (e.g. exported from SideInstaller) so PPSign signs
	/// with that existing certificate instead of asking Apple for a new one.
	func importCertificate(data: Data, password: String) async throws {
		let session = try await certSession()
		_ = try await Self._jsonCall { out, error in
			data.withUnsafeBytes { bytes in
				si_cert_import(
					session,
					bytes.bindMemory(to: UInt8.self).baseAddress,
					data.count,
					password,
					out, error
				)
			}
		}
	}

	/// Exports the signing certificate as a .p12 at `path`.
	func exportCertificate(serialNumber: String, password: String, to path: String) async throws {
		let session = try await certSession()
		try await Self._voidCall { error in
			si_cert_export(session, serialNumber, password, path, error)
		}
	}

	func appIDs() async throws -> [AppIDEntry] {
		let session = try await certSession()
		let json = try await Self._jsonCall { out, error in
			si_appid_list(session, out, error)
		}
		let array = json as? [[String: Any]] ?? []
		return array.map { entry in
			AppIDEntry(
				appIDID: entry["app_id_id"] as? String ?? "",
				identifier: entry["identifier"] as? String ?? "",
				name: entry["name"] as? String ?? "",
				enabledFeatures: entry["enabled_features"] as? [String] ?? [],
				expirationDate: Self._date(entry["expiration_date"])
			)
		}
	}

	/// Lists the selected team's App IDs and reports what signing an app with
	/// `bundleID` would cost: which App ID `si_sign_ipa` would register and how
	/// many slots remain. Registers nothing.
	func appIDQuota(bundleID: String) async throws -> AppIDQuota {
		try await _ensureSession()
		guard let session else {
			throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
		}
		let json = try await Self._jsonCall { out, error in
			si_appid_quota(session, bundleID, out, error)
		}
		guard let object = json as? [String: Any] else {
			throw RustEngineError(message: .localized("Couldn't read the App ID quota."))
		}
		return AppIDQuota(
			newIDs: object["new_ids"] as? [String] ?? [],
			available: (object["available"] as? NSNumber)?.intValue,
			max: (object["max"] as? NSNumber)?.intValue,
			nextExpiry: Self._date(object["next_expiry"])
		)
	}

	/// Enables capabilities; returns per-capability results JSON.
	func enableCapabilities(appIDID: String, capabilities: [String]) async throws -> [[String: Any]] {
		let session = try await certSession()
		let json = try await Self._jsonCall { out, error in
			si_appid_enable(session, appIDID, capabilities.joined(separator: ","), out, error)
		}
		return json as? [[String: Any]] ?? []
	}

	// MARK: Helpers

	private nonisolated static func _date(_ value: Any?) -> Date? {
		if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
		if let seconds = value as? Int { return Date(timeIntervalSince1970: Double(seconds)) }
		if let text = value as? String {
			let formatter = ISO8601DateFormatter()
			if let date = formatter.date(from: text) { return date }
			formatter.formatOptions.insert(.withFractionalSeconds)
			return formatter.date(from: text)
		}
		return nil
	}

	private nonisolated static func _jsonCall(
		_ call: @escaping (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
						  UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
	) async throws -> Any {
		let result: Result<Any, Error> = await Task.detached(priority: .userInitiated) {
			var json: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = call(&json, &error)
			if rc == 0, let json {
				let data = Data(String(cString: json).utf8)
				si_string_free(json)
				let object = (try? JSONSerialization.jsonObject(with: data)) ?? []
				return .success(object)
			}
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value
		return try result.get()
	}

	private nonisolated static func _voidCall(
		_ call: @escaping (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
	) async throws {
		let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
			var error: UnsafeMutablePointer<CChar>?
			let rc = call(&error)
			if rc == 0 { return .success(()) }
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value
		try result.get()
	}
}
