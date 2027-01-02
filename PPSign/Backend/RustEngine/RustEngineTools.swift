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

/// Owns the Rust certificate/App ID session (`CertSession`) and runs every
/// FFI call that touches it on one serial queue.
///
/// `CertSession` is not thread-safe (Rust hands out `&mut` to it and borrows
/// one tokio runtime), so sign-in, certificate calls, App ID calls and
/// freeing it are all serialized here. A cached session is reused only for
/// the same account, team and anisette server.
final class CertSessionStore {
	static let shared = CertSessionStore()

	private let queue = DispatchQueue(label: "com.linkpass.ppsign.cert-session", qos: .userInitiated)
	private var session: OpaquePointer?
	private var cacheKey: String?

	private init() {}

	/// Runs `work` with the session for `key`, signing in with `signIn` first
	/// when no session is cached for that key.
	func withSession<T>(
		key: String,
		signIn: @escaping () throws -> OpaquePointer,
		_ work: @escaping (OpaquePointer) throws -> T
	) async throws -> T {
		try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
			queue.async {
				do {
					let active: OpaquePointer
					if let session = self.session, self.cacheKey == key {
						active = session
					} else {
						let fresh = try signIn()
						if let old = self.session { si_cert_session_free(old) }
						self.session = fresh
						self.cacheKey = key
						active = fresh
					}
					continuation.resume(returning: try work(active))
				} catch {
					continuation.resume(throwing: error)
				}
			}
		}
	}

	/// Frees the cached session and forgets its cache key. With `accountID`,
	/// only when the cached session belongs to that account. Runs behind any
	/// call already in flight.
	func reset(forAccountID accountID: String? = nil) {
		queue.async {
			if let accountID, self.cacheKey?.hasPrefix("\(accountID.lowercased())|") != true {
				return
			}
			if let session = self.session { si_cert_session_free(session) }
			self.session = nil
			self.cacheKey = nil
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
		/// capabilityType ids enabled on this App ID, mapped by RustCore from
		/// the plist feature keys through its single capability table.
		var enabledCapabilities: [String] = []
		var expirationDate: Date? = nil
		var id: String { appIDID }
	}

	/// Drops the cached certificate/App ID session when `accountID` is deleted.
	func forgetCertSession(accountID: String) {
		CertSessionStore.shared.reset(forAccountID: accountID)
	}

	/// Runs `work` with the certificate session for the selected account.
	/// Signs in with the saved password (2FA/team prompts publish through the
	/// same properties as sign-in) when no session is cached for the same
	/// account, team and anisette server. The session is reused only when all
	/// three still match.
	private func withCertSession<T>(
		_ work: @escaping (OpaquePointer) throws -> T
	) async throws -> T {
		guard let account = AppleAccountStore.selected,
			  let password = AppleAccountStore.password(for: account.email) else {
			throw RustEngineError(message: .localized("Add an Apple ID first"))
		}
		let bridge = self.bridge
		let storage = Self.storageDirectory.path
		let anisette = AnisetteSettings.url
		let teamID = account.teamID ?? ""
		let context = Unmanaged.passUnretained(bridge).toOpaque()
		let key = "\(account.id)|\(teamID)|\(anisette)"
		return try await CertSessionStore.shared.withSession(key: key, signIn: {
			var session: OpaquePointer?
			var summary: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_cert_signin(
				account.email, password, anisette, "PPSign", storage,
				teamID,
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
			if rc == 0, let session { return session }
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			throw RustEngineError(message: message)
		}, work)
	}

	func devCertificates() async throws -> [DevCertificate] {
		let json = try await withCertSession { session in
			try Self._jsonCallSync { out, error in
				si_cert_list(session, out, error)
			}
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
		try await withCertSession { session in
			try Self._voidCallSync { error in
				si_cert_revoke(session, serialNumber, error)
			}
		}
	}

	/// Imports a .p12 (e.g. exported from SideInstaller) so PPSign signs
	/// with that existing certificate instead of asking Apple for a new one.
	func importCertificate(data: Data, password: String) async throws {
		_ = try await withCertSession { session in
			try Self._jsonCallSync { out, error in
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
	}

	/// Exports the signing certificate as a .p12 at `path`.
	func exportCertificate(serialNumber: String, password: String, to path: String) async throws {
		try await withCertSession { session in
			try Self._voidCallSync { error in
				si_cert_export(session, serialNumber, password, path, error)
			}
		}
	}

	func appIDs() async throws -> [AppIDEntry] {
		let json = try await withCertSession { session in
			try Self._jsonCallSync { out, error in
				si_appid_list(session, out, error)
			}
		}
		let array = json as? [[String: Any]] ?? []
		return array.map { entry in
			AppIDEntry(
				appIDID: entry["app_id_id"] as? String ?? "",
				identifier: entry["identifier"] as? String ?? "",
				name: entry["name"] as? String ?? "",
				enabledFeatures: entry["enabled_features"] as? [String] ?? [],
				enabledCapabilities: entry["enabled_capabilities"] as? [String] ?? [],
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
		let json = try await withCertSession { session in
			try Self._jsonCallSync { out, error in
				si_appid_enable(session, appIDID, capabilities.joined(separator: ","), out, error)
			}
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

	/// Synchronous JSON FFI call, for use inside `withCertSession`'s serial queue.
	private nonisolated static func _jsonCallSync(
		_ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
				  UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
	) throws -> Any {
		var json: UnsafeMutablePointer<CChar>?
		var error: UnsafeMutablePointer<CChar>?
		let rc = call(&json, &error)
		if rc == 0, let json {
			let data = Data(String(cString: json).utf8)
			si_string_free(json)
			return (try? JSONSerialization.jsonObject(with: data)) ?? []
		}
		let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
		if let error { si_string_free(error) }
		throw RustEngineError(message: message)
	}

	/// Synchronous void FFI call, for use inside `withCertSession`'s serial queue.
	private nonisolated static func _voidCallSync(
		_ call: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
	) throws {
		var error: UnsafeMutablePointer<CChar>?
		let rc = call(&error)
		if rc == 0 { return }
		let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
		if let error { si_string_free(error) }
		throw RustEngineError(message: message)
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
}
