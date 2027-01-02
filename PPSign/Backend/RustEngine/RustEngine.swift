//
//  PPSign
//
//  Swift wrapper over the unified Rust engine (RustCore/, SideInstallerFFI):
//  Apple ID sign-in with 2FA and team callbacks, IPA signing, anisette
//  server selection, and sideloaded-app enumeration over the RSD tunnel.
//  The Rust core is incorporated from SideInstaller by FrizzleM
//  (https://github.com/FrizzleM/SideInstaller); see RustCore/README.md.
//

import Foundation
import Security
import SideInstallerFFI

// MARK: - Errors

struct RustEngineError: LocalizedError {
	let message: String
	var errorDescription: String? { message }
}

// MARK: - Anisette

struct AnisetteServer: Identifiable, Hashable, Decodable {
	let name: String
	let address: String
	var id: String { address }

	/// Default for a first sign-in: iLoader's. lillq's pool, the default until
	/// now, is offline indefinitely (2026-12-24).
	static let fallback = AnisetteServer(name: "iLoader (Mac ADI)", address: "https://ani.iloader.app")

	/// lillq's pool, kept on the list for when it comes back.
	static let lillq = AnisetteServer(name: "lillq", address: "https://anisette.lillq.me")

	static let bundledDefaults: [AnisetteServer] = [
		fallback,
		AnisetteServer(name: "iLoader 2 (Mac ADI)", address: "https://ani2.iloader.app"),
		AnisetteServer(name: "SideStore (New)", address: "https://new.ani.sidestore.io"),
		AnisetteServer(name: "StikStore (Mac ADI)", address: "https://ani3.stikstore.app"),
		AnisetteServer(name: "StikStore 2 (Mac ADI)", address: "https://ani2.stikstore.app"),
		AnisetteServer(name: "jkcoxson (Mac ADI)", address: "https://mac-ani.jkcoxson.com"),
		AnisetteServer(name: "jkcoxson", address: "https://ani.jkcoxson.com"),
		AnisetteServer(name: "SideStore", address: "https://ani.sidestore.io"),
		AnisetteServer(name: "SideStore (.app)", address: "https://ani.sidestore.app"),
		lillq,
	]

	private struct ServerList: Decodable { let servers: [AnisetteServer] }

	static func fetchList() async throws -> [AnisetteServer] {
		var request = URLRequest(url: URL(string: "https://servers.sidestore.io/servers.json")!)
		request.setValue("PPSign", forHTTPHeaderField: "User-Agent")
		let (data, _) = try await URLSession.shared.data(for: request)
		let servers = try JSONDecoder().decode(ServerList.self, from: data).servers
		return [fallback] + servers.filter { $0.address != fallback.address && $0.address != lillq.address } + [lillq]
	}
}

enum AnisetteSettings {
	static let urlKey = "PPSign.anisetteURL"
	static let autoKey = "PPSign.anisetteAuto"

	static var url: String {
		get { UserDefaults.standard.string(forKey: urlKey) ?? AnisetteServer.fallback.address }
		set { UserDefaults.standard.set(newValue, forKey: urlKey) }
	}

	static var auto: Bool {
		get { UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true }
		set { UserDefaults.standard.set(newValue, forKey: autoKey) }
	}

	// MARK: Server groups (SideInstaller 2.7.0)

	/// macOS-ADI servers share identities with each other; jkcoxson's name a Mac
	/// Apple spells differently and have their own group; lillq's pool is
	/// offline and tried last.
	private static let macOrder = ["ani.iloader.app", "new.ani.sidestore.io", "ani3.stikstore.app",
	                              "ani2.stikstore.app", "ani2.iloader.app"]
	private static let newerMacOrder = ["mac-ani.jkcoxson.com", "ani.jkcoxson.com"]
	private static let poolHosts: Set<String> = ["anisette.lillq.me"]
	private static let windowsHosts: Set<String> = ["win.ani.sidestore.io"]

	private static func host(_ address: String) -> String {
		URL(string: address)?.host?.lowercased() ?? address.lowercased()
	}

	/// Which ADI library the server runs: 0 macOS, 1 jkcoxson's macOS, 2 lillq's
	/// pool, 3 Windows, 4 Android or unknown.
	static func group(_ address: String) -> Int {
		let h = host(address)
		if macOrder.contains(h) { return 0 }
		if newerMacOrder.contains(h) { return 1 }
		if poolHosts.contains(h) { return 2 }
		if windowsHosts.contains(h) { return 3 }
		return 4
	}

	/// Auto tries the saved server first, then the rest of the known list:
	/// macOS-ADI servers, jkcoxson's, lillq's pool (offline), Windows, others.
	static func candidates(from servers: [AnisetteServer]) -> [String] {
		guard auto else { return [url] }
		let pick = url
		let addresses = [pick] + servers.map(\.address)
		var ordered: [String] = []
		var seen = Set<String>()
		func add(_ address: String) {
			if seen.insert(address).inserted { ordered.append(address) }
		}
		func grouped(_ kind: Int, order: [String] = []) -> [String] {
			let all = addresses.filter { AnisetteSettings.group($0) == kind }
			let preferred = order.compactMap { h in all.first { host($0) == h } }
			return preferred + all.filter { a in !preferred.contains(a) }
		}
		let pickGroup = AnisetteSettings.group(pick)
		// lillq is offline: a pick left on it waits its turn after the Mac servers.
		if pickGroup != 2 { add(pick) }
		switch pickGroup {
		case 0: grouped(0, order: macOrder).forEach(add)
		case 1: grouped(1, order: newerMacOrder).forEach(add)
		case 3: grouped(3).forEach(add)
		default: break
		}
		for kind in [0, 1, 2, 3, 4] where kind != pickGroup {
			grouped(kind, order: kind == 0 ? macOrder : kind == 1 ? newerMacOrder : []).forEach(add)
		}
		return ordered
	}
}

// MARK: - Accounts (Keychain)

struct AppleAccount: Identifiable, Codable, Equatable {
	var email: String
	var teamID: String?
	var teamName: String?
	var id: String { email.lowercased() }
}

enum AppleAccountStore {
	private static let service = "com.linkpass.ppsign.appleid"
	private static let accountsKey = "PPSign.appleAccounts"
	static let selectedKey = "PPSign.selectedAppleAccount"

	private static let _accountsLock = NSLock()
	private static var _accountsCache: [AppleAccount]?

	static var accounts: [AppleAccount] {
		get {
			_accountsLock.lock()
			if let cached = _accountsCache {
				_accountsLock.unlock()
				return cached
			}
			_accountsLock.unlock()

			let decoded: [AppleAccount]
			if let data = UserDefaults.standard.data(forKey: accountsKey),
			   let accounts = try? JSONDecoder().decode([AppleAccount].self, from: data) {
				decoded = accounts
			} else {
				decoded = []
			}
			_accountsLock.lock()
			_accountsCache = decoded
			_accountsLock.unlock()
			return decoded
		}
		set {
			UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: accountsKey)
			_accountsLock.lock()
			_accountsCache = newValue
			_accountsLock.unlock()
		}
	}

	static var selected: AppleAccount? {
		let id = UserDefaults.standard.string(forKey: selectedKey)
		return accounts.first { $0.id == id } ?? accounts.first
	}

	static func select(_ account: AppleAccount) {
		UserDefaults.standard.set(account.id, forKey: selectedKey)
	}

	static func upsert(_ account: AppleAccount, password: String?) {
		var all = accounts
		if let index = all.firstIndex(where: { $0.id == account.id }) {
			all[index] = account
		} else {
			all.append(account)
		}
		accounts = all
		if let password { savePassword(password, for: account.email) }
		select(account)
	}

	static func remove(_ account: AppleAccount) {
		accounts = accounts.filter { $0.id != account.id }
		deletePassword(for: account.email)
		_ = si_forget_apple_session(RustEngine.storageDirectory.path, account.email)
		if selected == nil {
			UserDefaults.standard.removeObject(forKey: selectedKey)
		}
	}

	static func password(for email: String) -> String? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: email.lowercased(),
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne
		]
		var item: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
			  let data = item as? Data
		else { return nil }
		return String(data: data, encoding: .utf8)
	}

	private static func savePassword(_ password: String, for email: String) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: email.lowercased()
		]
		let attributes: [String: Any] = [
			kSecValueData as String: Data(password.utf8),
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		]
		if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
			SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
		}
	}

	private static func deletePassword(for email: String) {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: email.lowercased()
		]
		SecItemDelete(query as CFDictionary)
	}
}

// MARK: - Sign-in prompts

struct TwoFactorRequest: Identifiable {
	let id = UUID()
	let method: String
	let numbers: [(id: Int, number: String, pushMode: String)]
	let lastError: String?
}

struct TeamChoice: Identifiable {
	let teamID: String
	let name: String
	let kind: String
	var id: String { teamID }
}

/// Bridges the blocking Rust callbacks to SwiftUI: the Rust thread waits on
/// a semaphore while the UI collects the answer.
final class SignInPromptBridge {
	private let semaphore = DispatchSemaphore(value: 0)
	private var answer: String?
	private let lock = NSLock()

	func ask(_ publish: @escaping () -> Void) -> String? {
		DispatchQueue.main.async(execute: publish)
		// Never hang forever: an unanswered prompt (sheet not shown)
		// must not wedge sign-in for the rest of the session.
		_ = semaphore.wait(timeout: .now() + 300)
		lock.lock()
		defer { lock.unlock() }
		return answer
	}

	func respond(_ value: String?) {
		lock.lock()
		answer = value
		lock.unlock()
		semaphore.signal()
	}
}

// MARK: - Engine

@MainActor
final class RustEngine: ObservableObject {
	static let shared = RustEngine()

	@Published private(set) var isSigningIn = false
	@Published var twoFactorRequest: TwoFactorRequest?
	@Published var teamChoices: [TeamChoice]?
	@Published var certChoices: [(serial: String, name: String, machine: String)]?
	@Published private(set) var signedInAccount: AppleAccount?
	@Published private(set) var signInSummary: String?

	var session: OpaquePointer?
	let bridge = SignInPromptBridge()

	nonisolated static var storageDirectory: URL {
		let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
		let dir = base.appendingPathComponent("RustEngine", isDirectory: true)
		try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
		return dir
	}

	private init() {}

	// MARK: Sign-in

	/// Signs in (trying anisette candidates in Auto mode), prompting for 2FA
	/// and team selection through the published properties. On success the
	/// account and password are saved and the session is kept for signing.
	static func _describeNetworkOrTimeoutError(
		_ error: Error,
		step: String,
		server: String? = nil,
		elapsed: TimeInterval
	) -> RustEngineError {
		let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
		let lower = raw.lowercased()
		let secs = Int(elapsed.rounded())
		let target = server.flatMap { URL(string: $0)?.host ?? ($0.isEmpty ? nil : $0) }
		let whereText = target.map { "\(step) (\($0))" } ?? step

		let isTimeout = lower.contains("timed out")
			|| lower.contains("timeout")
			|| lower.contains("deadline")
			|| lower.contains("operation timed out")
			|| (error as NSError).code == NSURLErrorTimedOut
		if isTimeout {
			let hint = target != nil
				? "Check your network/proxy or switch the Anisette server in Settings → Apple ID."
				: "Check your network/proxy and try again."
			return RustEngineError(
				message: "\(whereText) timed out after \(secs)s. \(hint) Detail: \(raw)"
			)
		}
		if lower.contains("connection reset") || lower.contains("early eof") || lower.contains("broken pipe") {
			let hint = target != nil
				? "The connection was dropped by the server or proxy; try switching network/proxy or Anisette server."
				: "The connection was dropped by the server or proxy; try switching network/proxy."
			return RustEngineError(
				message: "\(whereText) lost connection after \(secs)s. \(hint) Detail: \(raw)"
			)
		}
		return RustEngineError(message: "\(whereText) failed after \(secs)s: \(raw)")
	}

	private func _startWaitLogger(step: String, server: String? = nil, log: ((String) -> Void)?) -> Task<Void, Never> {
		let target = server.flatMap { URL(string: $0)?.host ?? ($0.isEmpty ? nil : $0) }
		let whereText = target.map { "\(step) (\($0))" } ?? step
		return Task {
			var total = 0
			for delay in [15, 15, 30] {
				try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
				if Task.isCancelled { return }
				total += delay
				let msg = "Still waiting for \(whereText)... (elapsed \(total)s)"
				FileLogger.log(msg, category: "appleid")
				log?(msg)
			}
		}
	}

	nonisolated static func maskedEmail(_ email: String) -> String {
		let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
		guard let atIndex = trimmed.firstIndex(of: "@") else {
			return trimmed.isEmpty ? "" : "***"
		}
		let local = trimmed[..<atIndex]
		let domain = trimmed[atIndex...]
		guard !local.isEmpty else { return "***\(domain)" }
		let prefix = local.prefix(1)
		return "\(prefix)***\(domain)"
	}

	nonisolated static func maskedTeamID(_ teamID: String?) -> String {
		guard let raw = teamID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
			return "?"
		}
		guard raw.count > 4 else { return "***" }
		return "\(raw.prefix(2))***\(raw.suffix(2))"
	}

	nonisolated static func maskedTeamName(_ name: String) -> String {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty else { return "***" }
		return "\(trimmed.prefix(1))***"
	}

	func signIn(
		email: String,
		password: String,
		teamID: String?,
		servers: [AnisetteServer],
		log: ((String) -> Void)? = nil
	) async throws -> AppleAccount {
		if isSigningIn {
			// Previous attempt may be wedged on an unanswered prompt;
			// cancel it and give it a moment to unwind.
			log?("Previous sign-in still active; cancelling it...")
			cancelPrompts()
			for _ in 0..<50 where isSigningIn {
				try await Task.sleep(nanoseconds: 100_000_000)
			}
			guard !isSigningIn else { throw RustEngineError(message: .localized("Sign-in already in progress")) }
		}
		isSigningIn = true
		defer { isSigningIn = false }

		let bridge = self.bridge
		let candidates = AnisetteSettings.candidates(from: servers)

		FileLogger.log("sign-in started candidates=\(candidates.count)", category: "appleid")
		log?("Starting Apple ID sign-in for \(Self.maskedEmail(email)) (\(candidates.count) Anisette server candidate(s))")
		var lastError: Error?
		// Each server tries up to 20 anisette identities on -29004. After two
		// servers of the same kind refuse them all, another won't be luck.
		var mismatchedServers: [Bool: Int] = [:]
		for (index, anisette) in candidates.enumerated() {
			let host = URL(string: anisette)?.host ?? anisette
			let startedAt = Date()
			log?("Signing in via Anisette server [\(index + 1)/\(candidates.count)]: \(host)")
			let waitTask = _startWaitLogger(step: "Apple ID sign-in", server: anisette, log: log)
			defer { waitTask.cancel() }
			do {
				let summary = try await _performSignIn(
					email: email, password: password, anisette: anisette,
					teamID: teamID, bridge: bridge
				)
				waitTask.cancel()
				let elapsed = Date().timeIntervalSince(startedAt)
				let team = Self.team(fromSummary: summary)
				let account = AppleAccount(email: email, teamID: team?.id, teamName: team?.name)
				AppleAccountStore.upsert(account, password: password)
				if AnisetteSettings.auto { AnisetteSettings.url = anisette }
				signedInAccount = account
				signInSummary = summary
				let teamText = team.map { "\(Self.maskedTeamName($0.name)) (\(Self.maskedTeamID($0.id)))" } ?? "default"
				FileLogger.log("sign-in succeeded team=\(Self.maskedTeamID(team?.id)) anisette=\(anisette) elapsed=\(Int(elapsed.rounded()))s", category: "appleid")
				log?("Apple ID sign-in succeeded: team=\(teamText) via \(host) (\(String(format: "%.1f", elapsed))s)")
				return account
			} catch {
				waitTask.cancel()
				let elapsed = Date().timeIntervalSince(startedAt)
				let formatted = Self._describeNetworkOrTimeoutError(error, step: "Apple ID sign-in", server: anisette, elapsed: elapsed)
				FileLogger.log("sign-in failed anisette=\(anisette) elapsed=\(Int(elapsed.rounded()))s: \(error.localizedDescription)", category: "appleid")
				log?("Sign-in attempt failed: \(formatted.localizedDescription)")
				lastError = formatted
				let text = error.localizedDescription.lowercased()
				// Apple refused every anisette identity this server offered (-29004).
				if text.contains("-29004") || text.contains("environment mismatch") {
					let isWindows = AnisetteSettings.group(anisette) == 3
					mismatchedServers[isWindows, default: 0] += 1
					if mismatchedServers[isWindows, default: 0] >= 2 { throw formatted }
					log?("Switching to next Anisette server after -29004 environment mismatch...")
					continue
				}
				// A wrong password or cancelled prompt fails the same way on
				// every anisette server; only keep trying on server-side
				// anisette failures, which mention anisette in the message.
				if !text.contains("anisette") { throw formatted }
				log?("Switching to next Anisette server...")
			}
		}
		throw lastError ?? RustEngineError(message: .localized("Sign-in failed"))
	}

	private func _performSignIn(email: String, password: String, anisette: String, teamID: String?, bridge: SignInPromptBridge) async throws -> String {
		let storage = Self.storageDirectory.path
		let context = Unmanaged.passUnretained(bridge).toOpaque()

		let result: Result<(OpaquePointer, String), Error> = await Task.detached(priority: .userInitiated) {
			var session: OpaquePointer?
			var summary: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_apple_signin(
				email, password, anisette, "PPSign", storage, 1, teamID ?? "",
				{ ctx, requestJSON, outBuf, bufLen in
					guard let ctx, let requestJSON, let outBuf else { return 0 }
					let bridge = Unmanaged<SignInPromptBridge>.fromOpaque(ctx).takeUnretainedValue()
					let json = String(cString: requestJSON)
					let answer = bridge.ask {
						RustEngine.shared._presentTwoFactor(json)
					}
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
					let answer = bridge.ask {
						RustEngine.shared._presentTeams(json)
					}
					guard let answer else { return 0 }
					answer.withCString { src in
						strncpy(outBuf, src, bufLen - 1)
						outBuf[bufLen - 1] = 0
					}
					return 1
				},
				context, &session, &summary, &error
			)
			if rc == 0, let session {
				let text = summary.map { String(cString: $0) } ?? ""
				if let summary { si_string_free(summary) }
				return .success((session, text))
			}
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value

		switch result {
		case .success(let (newSession, summary)):
			if let old = session { si_sign_session_free(old) }
			session = newSession
			return summary
		case .failure(let error):
			throw error
		}
	}

	nonisolated func _presentTwoFactor(_ json: String) {
		MainActor.assumeIsolated { _presentTwoFactorOnMain(json) }
	}

	private func _presentTwoFactorOnMain(_ json: String) {
		var method = "device"
		var numbers: [(id: Int, number: String, pushMode: String)] = []
		var lastError: String?
		if let data = json.data(using: .utf8),
		   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
			method = object["method"] as? String ?? method
			lastError = object["lastError"] as? String
			for entry in object["numbers"] as? [[String: Any]] ?? [] {
				if let id = entry["id"] as? Int, let number = entry["number"] as? String {
					numbers.append((id, number, entry["pushMode"] as? String ?? "sms"))
				}
			}
		}
		twoFactorRequest = TwoFactorRequest(method: method, numbers: numbers, lastError: lastError)
	}

	nonisolated func _presentTeams(_ json: String) {
		MainActor.assumeIsolated { _presentTeamsOnMain(json) }
	}

	private func _presentTeamsOnMain(_ json: String) {
		if let data = json.data(using: .utf8),
		   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
		   let certs = object["certs"] as? [[String: Any]] {
			certChoices = certs.compactMap { entry in
				guard let serial = entry["serial"] as? String else { return nil }
				return (serial, entry["name"] as? String ?? "", entry["machine"] as? String ?? "")
			}
			return
		}
		var choices: [TeamChoice] = []
		if let data = json.data(using: .utf8),
		   let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
			for entry in array {
				if let id = entry["teamId"] as? String {
					choices.append(TeamChoice(
						teamID: id,
						name: entry["name"] as? String ?? "",
						kind: entry["kind"] as? String ?? "unknown"
					))
				}
			}
		}
		teamChoices = choices
	}

	func answerTwoFactor(code: String) {
		twoFactorRequest = nil
		bridge.respond("{\"action\":\"code\",\"code\":\"\(code)\"}")
	}

	func answerTwoFactor(action: String, numberID: Int? = nil) {
		twoFactorRequest = nil
		if let numberID {
			bridge.respond("{\"action\":\"\(action)\",\"id\":\(numberID)}")
		} else {
			bridge.respond("{\"action\":\"\(action)\"}")
		}
	}

	func answerTeam(_ teamID: String?) {
		teamChoices = nil
		bridge.respond(teamID)
	}

	func answerCert(_ serial: String?) {
		certChoices = nil
		bridge.respond(serial)
	}

	func cancelPrompts() {
		twoFactorRequest = nil
		teamChoices = nil
		certChoices = nil
		bridge.respond(nil)
	}

	static func team(fromSummary summary: String) -> (name: String, id: String)? {
		// "team: <name> (<team ID>)"
		guard let open = summary.lastIndex(of: "("),
			  let close = summary.lastIndex(of: ")"), open < close
		else { return nil }
		let id = String(summary[summary.index(after: open)..<close])
		guard id.count == 10, id.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
		var name = summary[..<open].trimmingCharacters(in: .whitespaces)
		if name.hasPrefix("team:") {
			name = String(name.dropFirst("team:".count)).trimmingCharacters(in: .whitespaces)
		}
		return (name, id)
	}

	func signOut() {
		if let session { si_sign_session_free(session) }
		session = nil
		signedInAccount = nil
		signInSummary = nil
		// The developer (certificate/App ID) session belongs to the same
		// Apple ID; drop it together with the signing session.
		CertSessionStore.shared.reset()
	}

	var hasSession: Bool { session != nil }

	// MARK: Signing

	/// Signs the IPA (or .app) at `path` with the signed-in Apple ID.
	/// Returns the signed .app bundle path. Registers the App ID and
	/// provisioning profile with Apple as needed.
	func signIPA(
		at path: String,
		udid: String?,
		deviceName: String?,
		log: ((String) -> Void)? = nil
	) async throws -> String {
		guard let session else {
			throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
		}
		let pairing = HeartbeatManager.signingPairingPath() ?? ""
		let startedAt = Date()
		let udidLabel = (udid?.isEmpty == false) ? "present" : "missing"
		let pairingLabel = pairing.isEmpty ? "none" : "present"
		log?("Calling Apple ID signing core (deviceUDID=\(udidLabel), pairing=\(pairingLabel))")
		let waitTask = _startWaitLogger(step: "Apple ID signing", server: nil, log: log)
		defer { waitTask.cancel() }
		let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
			var signed: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_sign_ipa(
				session, path, udid ?? "", deviceName ?? "",
				pairing,
				2, 1, "", &signed, &error
			)
			if rc == 0, let signed {
				let text = String(cString: signed)
				si_string_free(signed)
				return .success(text)
			}
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value
		waitTask.cancel()
		let elapsed = Date().timeIntervalSince(startedAt)
		switch result {
		case .success(let signedPath):
			log?("Apple ID signing core finished in \(String(format: "%.1f", elapsed))s")
			return signedPath
		case .failure(let error):
			throw Self._describeNetworkOrTimeoutError(error, step: "Apple ID signing", server: nil, elapsed: elapsed)
		}
	}

	// MARK: Sideloaded apps

	struct SideloadedApp: Identifiable, Equatable, Codable {
		let bundleID: String
		let name: String?
		let version: String?
		let signerIdentity: String?
		let profileExpiry: Date?
		var teamID: String? = nil
		var profileName: String? = nil
		var id: String { bundleID }
	}

	/// Every sideloaded app on the device: installation_proxy entries with
	/// ProfileValidated (excluding TestFlight), matched to the latest-expiring
	/// provisioning profile from misagent. Requires a device connection.
	func sideloadedApps() async throws -> [SideloadedApp] {
		try await Task.detached(priority: .userInitiated) {
			let heartbeat = HeartbeatManager.shared
			let directProvider = heartbeat.shouldUseDirectLockdown() ? heartbeat.ensureDirectProvider() : nil
			let plists = try Self._installedAppPlists(heartbeat, directProvider: directProvider)
			let profiles = try Self._provisioningProfiles(heartbeat, directProvider: directProvider)
			return Self._match(apps: plists, profiles: profiles)
		}.value
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _ffiErrorText(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
		let message = error.pointee.message.map { String(cString: $0) } ?? ""
		return "code=\(error.pointee.code) subCode=\(error.pointee.sub_code) message=\(message)"
	}

	/// Connects installation_proxy on the live direct provider; when that
	/// connect fails, records the direct failure and falls back to loopback.
	static nonisolated func _connectInstallationProxy(
		_ heartbeat: HeartbeatManager,
		directProvider: HeartbeatManager.TcpProviderHandle?
	) throws -> OpaquePointer? {
		var client: OpaquePointer?
		var directFailure: String?
		if let directProvider {
			if let error = installation_proxy_connect(directProvider, &client) {
				let detail = _ffiErrorText(error)
				idevice_error_free(error)
				FileLogger.error(
					"apps: installation_proxy direct connect failed (\(detail)), falling back to loopback",
					category: "apps"
				)
				heartbeat.noteDirectConnectFailure()
				client = nil
				directFailure = .localized("Connection failed (%@)", arguments: detail)
			} else {
				return client
			}
		}
		do {
			try heartbeat.connectRSD(tryDirect: false) { installation_proxy_connect_rsd($0, $1, &client) }
		} catch {
			if let directFailure { throw Self._bothRoutesError(direct: directFailure, loopback: error) }
			throw error
		}
		return client
	}

	/// Connects misagent (provisioning profiles) on the live direct provider;
	/// when that connect fails, records the direct failure and falls back to
	/// loopback.
	static nonisolated func _connectMisagent(
		_ heartbeat: HeartbeatManager,
		directProvider: HeartbeatManager.TcpProviderHandle?
	) throws -> OpaquePointer? {
		var client: OpaquePointer?
		var directFailure: String?
		if let directProvider {
			if let error = misagent_connect(directProvider, &client) {
				let detail = _ffiErrorText(error)
				idevice_error_free(error)
				FileLogger.error(
					"profiles: misagent direct connect failed (\(detail)), falling back to loopback",
					category: "refresh"
				)
				heartbeat.noteDirectConnectFailure()
				client = nil
				directFailure = .localized("Connection failed (%@)", arguments: detail)
			} else {
				return client
			}
		}
		do {
			try heartbeat.connectRSD(tryDirect: false) { misagent_connect_rsd($0, $1, &client) }
		} catch {
			if let directFailure { throw Self._bothRoutesError(direct: directFailure, loopback: error) }
			throw error
		}
		return client
	}

	/// Combined error when direct failed to connect and the loopback fallback
	/// failed too.
	private nonisolated static func _bothRoutesError(direct: String, loopback: Error) -> IDeviceSwiftError {
		let loopbackReason = (loopback as? LocalizedError)?.errorDescription ?? String(describing: loopback)
		return IDeviceSwiftError(message: HeartbeatManager.routeFailureMessage(direct: direct, loopback: loopbackReason))
	}

	private nonisolated static func _installedAppPlists(
		_ heartbeat: HeartbeatManager,
		directProvider: HeartbeatManager.TcpProviderHandle?
	) throws -> [[String: Any]] {
		let client = try Self._connectInstallationProxy(heartbeat, directProvider: directProvider)
		guard let client else { throw RustEngineError(message: "installation_proxy client was null") }
		defer { installation_proxy_client_free(client) }

		var result: UnsafeMutableRawPointer?
		var count = 0
		try _check(installation_proxy_get_apps(client, nil, nil, 0, &result, &count))
		guard let result, count > 0 else { return [] }

		let apps = result.assumingMemoryBound(to: plist_t?.self)
		defer {
			for i in 0..<count { plist_free(apps[i]) }
			idevice_data_free(result.assumingMemoryBound(to: UInt8.self),
							  UInt(count * MemoryLayout<plist_t?>.stride))
		}

		var out: [[String: Any]] = []
		for i in 0..<count {
			var binary: UnsafeMutablePointer<CChar>?
			var length: UInt32 = 0
			guard plist_to_bin(apps[i], &binary, &length) == PLIST_ERR_SUCCESS,
				  let binary, length > 0 else { continue }
			let data = Data(bytes: binary, count: Int(length))
			plist_mem_free(binary)
			if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
			   let dict = plist as? [String: Any] {
				out.append(dict)
			}
		}
		return out
	}

	nonisolated static func _provisioningProfiles(
		_ heartbeat: HeartbeatManager,
		directProvider: HeartbeatManager.TcpProviderHandle?
	) throws -> [Data] {
		let client = try Self._connectMisagent(heartbeat, directProvider: directProvider)
		guard let client else { throw RustEngineError(message: "misagent client was null") }
		defer { misagent_client_free(client) }

		var profiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
		var lengths: UnsafeMutablePointer<Int>?
		var count = 0
		try _check(misagent_copy_all(client, &profiles, &lengths, &count))
		guard let profiles, let lengths else { return [] }
		defer { misagent_free_profiles(profiles, lengths, count) }

		return (0..<count).compactMap { i in
			profiles[i].map { Data(bytes: $0, count: lengths[i]) }
		}
	}

	private nonisolated static func _match(apps: [[String: Any]], profiles: [Data]) -> [SideloadedApp] {
		struct Profile {
			let appID: String // team-prefixed, may end in .*
			let expiry: Date
			let name: String?
			let teamID: String?
		}
		let parsed: [Profile] = profiles.compactMap { data in
			guard let plist = _profilePlist(data),
				  let entitlements = plist["Entitlements"] as? [String: Any],
				  let appID = entitlements["application-identifier"] as? String,
				  let expiry = plist["ExpirationDate"] as? Date
			else { return nil }
			return Profile(
				appID: appID,
				expiry: expiry,
				name: plist["Name"] as? String,
				teamID: (plist["TeamIdentifier"] as? [String])?.first
					?? appID.split(separator: ".").first.map(String.init)
			)
		}

		return apps.compactMap { app in
			guard app["ProfileValidated"] as? Bool == true,
				  let bundleID = app["CFBundleIdentifier"] as? String
			else { return nil }
			let entitlements = app["Entitlements"] as? [String: Any]
			// TestFlight: Apple-signed or beta entitlement.
			if entitlements?["beta-reports-active"] as? Bool == true { return nil }
			let signer = app["SignerIdentity"] as? String
			if signer?.hasPrefix("Apple") == true { return nil }

			let appID = entitlements?["application-identifier"] as? String
			let matched = parsed
				.filter { profile in
					if let appID { return profile.appID == appID }
					if profile.appID.hasSuffix(".*") {
						let prefix = String(profile.appID.dropLast(2))
						return bundleIDMatches(bundleID, prefix)
							|| profile.appID.hasSuffix("." + bundleID)
					}
					return profile.appID.hasSuffix("." + bundleID)
				}
				.max { $0.expiry < $1.expiry }

			return SideloadedApp(
				bundleID: bundleID,
				name: app["CFBundleDisplayName"] as? String ?? app["CFBundleName"] as? String,
				version: app["CFBundleShortVersionString"] as? String,
				signerIdentity: signer,
				profileExpiry: matched?.expiry,
				teamID: matched?.teamID,
				profileName: matched?.name
			)
		}
		.sorted { ($0.name ?? $0.bundleID) < ($1.name ?? $1.bundleID) }
	}

	/// Extracts the plist from a CMS-signed .mobileprovision blob.
	nonisolated static func _profilePlist(_ data: Data) -> [String: Any]? {
		guard let start = data.range(of: Data("<?xml".utf8)),
			  let end = data.range(of: Data("</plist>".utf8))
		else { return nil }
		let slice = data[start.lowerBound..<end.upperBound]
		return (try? PropertyListSerialization.propertyList(from: slice, format: nil)) as? [String: Any]
	}
}
