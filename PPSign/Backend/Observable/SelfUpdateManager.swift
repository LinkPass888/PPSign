import Foundation
import CoreData
import UIKit
import OSLog

enum SelfUpdateMethod: Int {
	case server = 0
	case idevice = 1
}

/// How this copy of PPSign was installed, read from its embedded
/// provisioning profile instead of guessing from the selected certificate.
enum SelfInstallIdentity: Equatable {
	case appleID(teamID: String?, teamName: String?)
	case certificate(teamID: String?, teamName: String?)
	case unknown

	var isAppleID: Bool {
		if case .appleID = self { return true }
		return false
	}
}

struct SelfUpdateRelease: Identifiable, Equatable {
	let id: Int
	let tag: String
	let version: String
	let title: String
	let notes: String
	let publishedAt: Date?
	let downloadURL: URL?
	let isPrerelease: Bool
	let isSemver: Bool

	var isInstalled: Bool { SelfUpdateManager.compare(version, Bundle.main.version) == .orderedSame }
}

enum SelfUpdatePhase: Equatable {
	case idle
	case downloading(Double)
	case importing
	case signing
	case installing
	case done
	case failed(String)
}

final class SelfUpdateManager: NSObject, ObservableObject {
	static let shared = SelfUpdateManager()

	@Published private(set) var latest: SelfUpdateRelease?
	@Published private(set) var latestSemver: SelfUpdateRelease?
	@Published private(set) var available: SelfUpdateRelease?
	@Published private(set) var isChecking = false
	@Published var phase: SelfUpdatePhase = .idle
	@Published private(set) var failureNeedsVPN = false
	@Published var installProgress: Double = 0
	@Published var presentUpdatePrompt = false

	private let _repo = "LinkPass888/PPSign"
	private let _perPage = 30
	/// Automatic launch checks wait this long after the last check; manual ones don't.
	private let _launchCheckTTL: TimeInterval = 6 * 60 * 60

	private enum Keys {
		static let autoCheck = "Feather.selfUpdateAutoCheck"
		static let ignored = "Feather.selfUpdateIgnored"
		static let lastCheck = "Feather.selfUpdateLastCheck"
		static let method = "Feather.installationMethod"
	}

	private var _downloadContinuation: CheckedContinuation<URL, Error>?
	private var _progressHandler: ((Double) -> Void)?
	private var _lastReportedPercent: Int = -1
	private var _flow: Task<Void, Never>?

	private override init() {
		super.init()
		UserDefaults.standard.register(defaults: [Keys.autoCheck: true])
	}

	// MARK: - Settings

	var isAutoCheckEnabled: Bool {
		get { UserDefaults.standard.bool(forKey: Keys.autoCheck) }
		set { UserDefaults.standard.set(newValue, forKey: Keys.autoCheck) }
	}

	var ignoredVersions: Set<String> {
		Set(UserDefaults.standard.stringArray(forKey: Keys.ignored) ?? [])
	}

	func resolvedCertificate() -> CertificatePair? {
		Storage.shared.certificate(for: UserDefaults.standard.string(forKey: Storage.selfUpdateCertificateKey))
			?? Storage.shared.selectedCertificate
	}

	/// How PPSign itself was installed. A free Apple ID profile lives 7 days
	/// and its app carries the team suffix in its bundle ID; a paid
	/// certificate profile lives a year and the app keeps its plain bundle ID.
	/// Without a readable embedded profile, a team-suffixed bundle ID among the
	/// saved accounts still identifies an Apple ID install.
	static let currentInstallIdentity: SelfInstallIdentity = {
		let bundleID = Bundle.main.bundleIdentifier ?? ""
		if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
		   let profile = CertificateReader(url).decoded {
			let teamID = profile.TeamIdentifier.first
			let teamSuffixed = teamID.map {
				bundleID.hasSuffix(".\($0)") && bundleID.count > $0.count + 1
			} ?? false
			let ttl = profile.TimeToLive > 0
				? TimeInterval(profile.TimeToLive)
				: profile.ExpirationDate.timeIntervalSince(profile.CreationDate)
			let personalTeam = profile.ProvisionsAllDevices != true
				&& ttl > 0 && ttl <= 10 * 24 * 60 * 60
			if teamSuffixed || personalTeam {
				return .appleID(teamID: teamID, teamName: profile.TeamName)
			}
			return .certificate(teamID: teamID, teamName: profile.TeamName)
		}
		for teamID in AppleAccountStore.accounts.compactMap(\.teamID)
		where bundleID.hasSuffix(".\(teamID)") {
			return .appleID(teamID: teamID, teamName: nil)
		}
		return .unknown
	}()

	var updateIdentity: SelfInstallIdentity { Self.currentInstallIdentity }

	/// The signed-in Apple ID's team when it differs from the team PPSign was
	/// installed by; an update would otherwise install as a second copy.
	var appleIDTeamMismatch: (signed: String, installed: String)? {
		guard case .appleID(let installed, _) = Self.currentInstallIdentity,
			  let installed,
			  let signed = AppleAccountStore.selected?.teamID,
			  signed != installed
		else { return nil }
		return (signed, installed)
	}

	var method: SelfUpdateMethod {
		get { SelfUpdateMethod(rawValue: UserDefaults.standard.integer(forKey: Keys.method)) ?? .server }
		set { UserDefaults.standard.set(newValue.rawValue, forKey: Keys.method); objectWillChange.send() }
	}

	var serverBaseURL: URL? {
		guard
			let url = Bundle.main.url(forResource: "SelfUpdateConfig", withExtension: "plist"),
			let dict = NSDictionary(contentsOf: url),
			let base = (dict["ServerBaseURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
			!base.isEmpty
		else { return nil }
		return URL(string: base)
	}

	var isServerConfigured: Bool { serverBaseURL != nil }

	var hasPairing: Bool {
		HeartbeatManager.hasAnyPairingFile()
	}

	var canSelfInstall: Bool {
		switch method {
		case .server: return isServerConfigured
		case .idevice: return hasPairing
		}
	}

	func ignore(_ version: String) {
		var set = ignoredVersions
		set.insert(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	func unignore(_ version: String) {
		var set = ignoredVersions
		set.remove(version)
		UserDefaults.standard.set(Array(set), forKey: Keys.ignored)
		recomputeAvailable()
	}

	// MARK: - Check

	@MainActor
	func checkOnLaunch() async {
		guard isAutoCheckEnabled else { return }
		if let last = UserDefaults.standard.object(forKey: Keys.lastCheck) as? Date,
		   Date().timeIntervalSince(last) < _launchCheckTTL {
			return
		}
		await check()
		if available != nil { presentUpdatePrompt = true }
	}

	@MainActor
	func check() async {
		guard !isChecking else { return }
		isChecking = true
		defer { isChecking = false }

		do {
			let releases = try await fetchReleases(page: 1)
			latest = releases.first { !$0.isPrerelease } ?? releases.first
			latestSemver = releases.first { $0.isSemver && !$0.isPrerelease }
			UserDefaults.standard.set(Date(), forKey: Keys.lastCheck)
			recomputeAvailable()
		} catch {
			Logger.misc.error("Self-update check failed: \(error.localizedDescription)")
		}
	}

	private func recomputeAvailable() {
		guard let candidate = latestSemver, Self.isSemver(Bundle.main.version) else { available = nil; return }
		let isNewer = SelfUpdateManager.compare(candidate.version, Bundle.main.version) == .orderedDescending
		available = (isNewer && !ignoredVersions.contains(candidate.version)) ? candidate : nil
	}

	// MARK: - Releases fetch (paginated)

	func fetchReleases(page: Int) async throws -> [SelfUpdateRelease] {
		var comps = URLComponents(string: "https://api.github.com/repos/\(_repo)/releases")!
		comps.queryItems = [
			URLQueryItem(name: "per_page", value: String(_perPage)),
			URLQueryItem(name: "page", value: String(page))
		]
		var request = URLRequest(url: comps.url!)
		GitHubTokenStore.authorize(&request)

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
			throw NSError(domain: "SelfUpdate", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Couldn't reach GitHub releases.")])
		}

		let raw = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
		return raw.compactMap(Self.parse)
	}

	private static func parse(_ json: [String: Any]) -> SelfUpdateRelease? {
		guard
			let id = json["id"] as? Int,
			let tag = json["tag_name"] as? String
		else { return nil }

		let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
		guard version.first?.isNumber == true else { return nil }

		let assets = json["assets"] as? [[String: Any]] ?? []
		let ipa = assets.first { ($0["name"] as? String)?.lowercased().hasSuffix(".ipa") == true }
		let downloadURL = (ipa?["browser_download_url"] as? String).flatMap(URL.init)

		var published: Date?
		if let str = json["published_at"] as? String {
			published = ISO8601DateFormatter().date(from: str)
		}

		return SelfUpdateRelease(
			id: id,
			tag: tag,
			version: version,
			title: (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tag,
			notes: (json["body"] as? String) ?? "",
			publishedAt: published,
			downloadURL: downloadURL,
			isPrerelease: (json["prerelease"] as? Bool) ?? false,
			isSemver: Self.isSemver(version)
		)
	}

	static func isSemver(_ version: String) -> Bool {
		version.range(of: #"^\d+(\.\d+)+$"#, options: .regularExpression) != nil
	}

	// MARK: - Version compare

	static func compare(_ a: String, _ b: String) -> ComparisonResult {
		VersionComparator.compare(a, b)
	}

	// MARK: - Install

	/// One cancellable task per run.
	@MainActor
	func beginUpdate(to release: SelfUpdateRelease) {
		_flow?.cancel()
		_flow = Task { await performUpdate(to: release) }
	}

	/// Called when the update sheet goes away. An update in progress keeps running in the
	/// background; only an idle, finished or failed flow is cleared for the next presentation.
	@MainActor
	func endFlow() {
		switch phase {
		case .downloading, .importing, .signing, .installing:
			return
		case .idle, .done, .failed:
			_flow?.cancel()
			_flow = nil
			phase = .idle
			installProgress = 0
			failureNeedsVPN = false
		}
	}

	@MainActor
	func performUpdate(to release: SelfUpdateRelease) async {
		failureNeedsVPN = false
		let plan = resolveSigningPlan()
		if case .unavailable(let message) = plan {
			phase = .failed(message)
			return
		}
		guard canSelfInstall else {
			let message: String
			if method == .server {
				message = .localized("The updater server isn't available in this build.")
			} else if plan.isAppleID {
				message = .localized("IDevice updates need a pairing file. Set it up in Settings → Installation, then try again.")
			} else {
				message = .localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch to Server.")
			}
			phase = .failed(message)
			return
		}

		installProgress = 0
		switch plan {
		case .certificate(let certificate):
			FileLogger.log("Update \(release.version) [\(method == .server ? "server" : "idevice")] cert=\(certificate.nickname ?? Storage.shared.getProvisionFileDecoded(for: certificate)?.Name ?? "?")", category: "update")
		case .appleID(let teamID):
			FileLogger.log("Update \(release.version) [idevice] apple-id team=\(teamID ?? "?")", category: "update")
		case .unavailable:
			break
		}

		let keepAlive = BackgroundTaskManager(
			taskName: "SelfUpdate",
			expirationTitle: .localized("Update continuing"),
			expirationBody: .localized("The update will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		do {
			switch plan {
			case .certificate(let certificate):
				switch method {
				case .server:
					let installed = try await installViaServer(release: release, certificate: certificate)
					phase = installed ? .done : .idle
				case .idevice:
					try await installViaIDevice(release: release, certificate: certificate)
					phase = .done
				}
			case .appleID(let teamID):
				try await installViaIDeviceAppleID(release: release, expectedTeamID: teamID)
				phase = .done
			case .unavailable:
				break
			}
		} catch is CancellationError {
			phase = .idle
		} catch let error as URLError where error.code == .cancelled {
			phase = .idle
		} catch {
			let reason = Self.describe(error)
			Logger.misc.error("Self-update failed: \(reason)")
			FileLogger.error("Failed: version=\(release.version) — \(reason)", category: "update")
			failureNeedsVPN = method == .idevice && Self.isLoopbackFailure(error)
			phase = .failed(reason)
		}
	}

	private enum SigningPlan {
		case certificate(CertificatePair)
		case appleID(teamID: String?)
		case unavailable(String)

		var isAppleID: Bool {
			if case .appleID = self { return true }
			return false
		}
	}

	/// The identity that can replace this copy of PPSign in place: whatever
	/// installed it wins, falling back to a selected certificate and then a
	/// signed-in Apple ID when the install source can't be read.
	@MainActor
	private func resolveSigningPlan() -> SigningPlan {
		let certificate = resolvedCertificate()
		let appleIDNeedsIDevice: String = .localized("Apple ID updates are signed on this device and need IDevice. Switch to idevice in Settings → Installation, then try again.")
		switch Self.currentInstallIdentity {
		case .appleID(let teamID, _):
			guard method == .idevice else { return .unavailable(appleIDNeedsIDevice) }
			guard let account = AppleAccountStore.selected else {
				return .unavailable(.localized("PPSign was installed with an Apple ID. Sign in with the same Apple ID in Settings → Apple ID, then try again."))
			}
			if let teamID, let signedTeamID = account.teamID, signedTeamID != teamID {
				return .unavailable(String.localized(
					"This Apple ID signs as team %@, but PPSign was installed by team %@. Sign in with the Apple ID that installed PPSign, or iOS will install a second copy instead of updating.",
					arguments: signedTeamID, teamID
				))
			}
			return .appleID(teamID: teamID)
		case .certificate:
			guard let certificate else {
				return .unavailable(.localized("No signing certificate is selected. Import or select the certificate you installed PPSign with in Settings → Certificates."))
			}
			return .certificate(certificate)
		case .unknown:
			if let certificate { return .certificate(certificate) }
			if AppleAccountStore.selected != nil {
				guard method == .idevice else { return .unavailable(appleIDNeedsIDevice) }
				return .appleID(teamID: nil)
			}
			return .unavailable(.localized("PPSign couldn't tell how it was installed. Import a certificate in Settings → Certificates, or sign in with your Apple ID in Settings → Apple ID, then try again."))
		}
	}

	private static func failure(_ message: String, code: Int = -8) -> NSError {
		NSError(domain: "SelfUpdate", code: code, userInfo: [NSLocalizedDescriptionKey: message])
	}

	/// Only failures caused by the loopback tunnel being down should offer LocalDevVPN;
	/// a missing certificate, pairing file, or unrelated error must not.
	private static func isLoopbackFailure(_ error: Error) -> Bool {
		let nsError = error as NSError
		return nsError.domain == "SelfUpdate" && nsError.code == -7
	}

	/// IDeviceSwift errors hide their text behind no LocalizedError, so reflect out the real message.
	static func describe(_ error: Error) -> String {
		var message: String?
		var code: Int?
		for child in Mirror(reflecting: error).children {
			if child.label == "_message", let value = child.value as? String, !value.isEmpty { message = value }
			if child.label == "_code", let value = child.value as? Int32 { code = Int(value) }
		}
		guard let message else { return error.localizedDescription }
		if let code, code != 0, code != -7001 { return "\(message) (\(code))" }
		return message
	}

	@MainActor
	private func installViaServer(release: SelfUpdateRelease, certificate: CertificatePair) async throws -> Bool {
		phase = .signing
		let installURL = try await requestServerSign(version: release.version, certificate: certificate)
		phase = .installing
		guard await UIApplication.shared.open(installURL) else { return false }
		return await pollInstallProgress()
	}

	/// True once the OTA install begins; false if it never starts (prompt dismissed) so the UI can reset.
	@MainActor
	private func pollInstallProgress() async -> Bool {
		guard let bundleId = Bundle.main.bundleIdentifier else { return false }
		var started = false
		var ticks = 0
		while ticks < 2400 && !Task.isCancelled {
			let raw = UIApplication.installProgress(for: bundleId) ?? 0
			if raw > 0 { started = true }
			_setInstallProgress(started ? min(1, max(0, (raw - 0.6) / 0.3)) : 0)
			if started && raw == 0 {
				_setInstallProgress(1)
				return true
			}
			if !started && ticks > 160 { return false }
			ticks += 1
			try? await Task.sleep(nanoseconds: 250_000_000)
		}
		return started
	}

	private func _setInstallProgress(_ value: Double) {
		if installProgress != value { installProgress = value }
	}

	@MainActor
	private func installViaIDevice(release: SelfUpdateRelease, certificate: CertificatePair) async throws {
		guard let url = release.downloadURL else {
			throw NSError(domain: "SelfUpdate", code: -1,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("This release has no downloadable IPA.")])
		}

		phase = .downloading(0)
		let ipa = try await download(from: url)

		phase = .importing
		let imported = try await withCheckedThrowingContinuation { (c: CheckedContinuation<AppInfoPresentable, Error>) in
			FR.handlePackageFile(ipa) { c.resume(with: $0) }
		}
		try? FileManager.default.removeItem(at: ipa)

		// A self-update must not leave its temp import/signed entries in the Library, whatever the outcome.
		var scratch: [AppInfoPresentable] = [imported]
		defer { scratch.forEach { Storage.shared.deleteApp(for: $0) } }

		phase = .signing
		var options = OptionsManager.shared.options
		options.appIdentifier = Bundle.main.bundleIdentifier
		options.appVersion = release.version
		options.escapeScan = false
		options.removeExtensions = false
		let signed = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Signed, Error>) in
			FR.signPackageFile(imported, using: options, icon: nil, certificate: certificate) { result in
				c.resume(with: result)
			}
		}
		scratch.append(signed)

		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: true)
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()

		scratch.forEach { Storage.shared.deleteApp(for: $0) }
		scratch.removeAll()

		try await ensureIDeviceRoute()

		let proxy = InstallationProxy(viewModel: viewModel)
		try await proxy.install(at: package, suspend: true)
	}

	/// Signs the update with the signed-in Apple ID and installs it over IDevice.
	/// The signed app must keep PPSign's exact bundle ID (team suffix included)
	/// or iOS installs a second copy instead of replacing it in place.
	@MainActor
	private func installViaIDeviceAppleID(release: SelfUpdateRelease, expectedTeamID: String?) async throws {
		guard let url = release.downloadURL else {
			throw Self.failure(.localized("This release has no downloadable IPA."), code: -1)
		}
		guard let installedBundleID = Bundle.main.bundleIdentifier else {
			throw Self.failure(.localized("PPSign couldn't tell how it was installed. Import a certificate in Settings → Certificates, or sign in with your Apple ID in Settings → Apple ID, then try again."))
		}

		phase = .downloading(0)
		let ipa = try await download(from: url)

		phase = .importing
		let imported = try await withCheckedThrowingContinuation { (c: CheckedContinuation<AppInfoPresentable, Error>) in
			FR.handlePackageFile(ipa) { c.resume(with: $0) }
		}
		try? FileManager.default.removeItem(at: ipa)

		// A self-update must not leave its temp import/signed entries in the Library, whatever the outcome.
		var scratch: [AppInfoPresentable] = [imported]
		defer { scratch.forEach { Storage.shared.deleteApp(for: $0) } }

		phase = .signing
		try await RustEngine.shared._ensureSession()
		guard let account = RustEngine.shared.signedInAccount ?? AppleAccountStore.selected else {
			throw Self.failure(.localized("PPSign was installed with an Apple ID. Sign in with the same Apple ID in Settings → Apple ID, then try again."))
		}
		let accountTeamID = account.teamID
		if let expectedTeamID, let accountTeamID, accountTeamID != expectedTeamID {
			throw Self.failure(String.localized(
				"This Apple ID signs as team %@, but PPSign was installed by team %@. Sign in with the Apple ID that installed PPSign, or iOS will install a second copy instead of updating.",
				arguments: accountTeamID, expectedTeamID
			))
		}

		// Apple ID signing appends the team suffix to the IPA's bundle ID. Check
		// that result before asking Apple to sign, so a mismatch fails without
		// registering anything.
		if let accountTeamID {
			let sourceBundleID = Storage.shared.getAppDirectory(for: imported)
				.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? imported.identifier
			if let sourceBundleID, !sourceBundleID.isEmpty {
				let suffix = ".\(accountTeamID)"
				let baseID = sourceBundleID.hasSuffix(suffix)
					? String(sourceBundleID.dropLast(suffix.count))
					: sourceBundleID
				let expectedSignedID = baseID + suffix
				guard expectedSignedID == installedBundleID else {
					throw Self.failure(String.localized(
						"The update would be signed with bundle ID %@ instead of %@, so it can't replace PPSign in place. Sign in with the Apple ID that installed PPSign.",
						arguments: expectedSignedID, installedBundleID
					))
				}
			}
		}

		var options = OptionsManager.shared.options
		options.appVersion = release.version
		options.escapeScan = false
		options.removeExtensions = false
		options.removeWatchApp = false
		options.removeProvisioning = false
		let signed = try await AppleIDSigner.sign(imported, options: options, confirmAppIDConsumption: false)
		scratch.append(signed)
		// The signer records a Library history entry; a self-update is not one.
		if let signedUUID = signed.uuid {
			InstallHistory.shared.remove([signedUUID])
			AppOrigins.shared.set(nil, for: signedUUID)
		}

		guard signed.identifier == installedBundleID else {
			throw Self.failure(String.localized(
				"The update would be signed with bundle ID %@ instead of %@, so it can't replace PPSign in place. Sign in with the Apple ID that installed PPSign.",
				arguments: signed.identifier ?? "?", installedBundleID
			))
		}

		phase = .installing
		let viewModel = InstallerStatusViewModel(isIdevice: true)
		let handler = ArchiveHandler(app: signed, viewModel: viewModel)
		try await handler.move()
		let package = try await handler.archive()

		scratch.forEach { Storage.shared.deleteApp(for: $0) }
		scratch.removeAll()

		try await ensureIDeviceRoute()

		let proxy = InstallationProxy(viewModel: viewModel)
		try await proxy.install(at: package, suspend: true)
	}

	@MainActor
	private func ensureIDeviceRoute() async throws {
		// Direct lockdown first, then the loopback route (with its pairing
		// prerequisite), matching the install route selection.
		let checks = await Task.detached(priority: .utility) {
			HeartbeatManager.shared.probeRoutes()
		}.value
		if checks.direct.isAvailable || checks.loopback.isAvailable { return }

		var loopback = checks.loopback
		let canUseLoopback = await Task.detached(priority: .utility) {
			HeartbeatManager.shared.hasLoopbackPrerequisite()
		}.value
		if LoopbackVPN.isAutoConnectEnabled, canUseLoopback {
			if await LoopbackVPN.ensureConnected() { return }
			loopback = await Task.detached(priority: .utility) {
				HeartbeatManager.shared.probeLoopbackRoute()
			}.value
		}
		let message = HeartbeatManager.routeFailureMessage(
			direct: checks.direct.reason ?? .localized("Not reachable"),
			loopback: loopback.reason ?? .localized("Not reachable")
		)
		throw NSError(domain: "SelfUpdate", code: -7, userInfo: [NSLocalizedDescriptionKey: message])
	}

	// MARK: - Server signing

	private func requestServerSign(version: String, certificate: CertificatePair) async throws -> URL {
		guard let base = serverBaseURL else {
			throw NSError(domain: "SelfUpdate", code: -4,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server isn't available in this build.")])
		}
		guard
			let p12URL = Storage.shared.getFile(.certificate, from: certificate),
			let provisionURL = Storage.shared.getFile(.provision, from: certificate),
			let p12Data = try? Data(contentsOf: p12URL),
			let provisionData = try? Data(contentsOf: provisionURL)
		else {
			throw NSError(domain: "SelfUpdate", code: -5,
						  userInfo: [NSLocalizedDescriptionKey: String.localized("Selected certificate files are missing.")])
		}

		let boundary = "PPSign-\(UUID().uuidString)"
		var body = Data()
		func field(_ name: String, _ value: String) {
			body.append("--\(boundary)\r\n")
			body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
			body.append("\(value)\r\n")
		}
		func file(_ name: String, _ filename: String, _ data: Data) {
			body.append("--\(boundary)\r\n")
			body.append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n")
			body.append("Content-Type: application/octet-stream\r\n\r\n")
			body.append(data)
			body.append("\r\n")
		}

		field("version", version)
		field("bundleId", Bundle.main.bundleIdentifier ?? "")
		field("p12password", certificate.password ?? "")
		file("p12", "certificate.p12", p12Data)
		file("provision", "profile.mobileprovision", provisionData)
		body.append("--\(boundary)--\r\n")

		// The remote updater server route keeps its original path.
		var request = URLRequest(url: base.appendingPathComponent("ryuksign/sign"))
		request.httpMethod = "POST"
		request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

		var lastError: Error = NSError(domain: "SelfUpdate", code: -6,
									   userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server returned no install link.")])

		for attempt in 0..<2 {
			let data: Data, response: URLResponse
			do {
				(data, response) = try await URLSession.shared.upload(for: request, from: body)
			} catch {
				lastError = error
				if attempt == 0 { try? await Task.sleep(nanoseconds: 2_000_000_000); continue }
				throw error
			}

			let status = (response as? HTTPURLResponse)?.statusCode ?? -1
			let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

			if (200..<300).contains(status) {
				guard let install = json?["install"] as? String, let url = URL(string: install) else {
					throw NSError(domain: "SelfUpdate", code: -6,
								  userInfo: [NSLocalizedDescriptionKey: String.localized("The updater server returned no install link.")])
				}
				return url
			}

			let rawBody = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
			FileLogger.error("sign HTTP \(status): \(rawBody)", category: "update")
			let code = json?["error"] as? String
			lastError = NSError(domain: "SelfUpdate", code: status,
								userInfo: [NSLocalizedDescriptionKey: Self.serverErrorMessage(status: status, code: code)])

			let transient = [500, 502, 503].contains(status)
			if transient && attempt == 0 {
				try? await Task.sleep(nanoseconds: 2_000_000_000)
				continue
			}
			throw lastError
		}
		throw lastError
	}

	private static func serverErrorMessage(status: Int, code: String?) -> String {
		switch code {
		case "unknown_version", "bad_version": return .localized("That version isn't a published release.")
		case "bad_cert": return .localized("Couldn't read your certificate. Check the certificate and its password.")
		case "bad_provision", "missing_provision": return .localized("Couldn't read your provisioning profile.")
		case "missing_p12": return .localized("Selected certificate files are missing.")
		case "bundle_not_allowed": return .localized("This build isn't permitted by the updater server.")
		case "rate_limited": return .localized("The updater is busy. Try again in a moment.")
		default:
			if status == 429 { return .localized("The updater is busy. Try again in a moment.") }
			return .localized("The update couldn't be prepared. Please try again.")
		}
	}

	// MARK: - Download

	private func download(from url: URL) async throws -> URL {
		let config = URLSessionConfiguration.default
		config.timeoutIntervalForRequest = 300
		config.timeoutIntervalForResource = 7200
		config.httpShouldUsePipelining = true
		config.allowsExpensiveNetworkAccess = true
		config.allowsConstrainedNetworkAccess = true
		config.httpMaximumConnectionsPerHost = 10
		config.waitsForConnectivity = false
		config.networkServiceType = .responsiveData
		config.multipathServiceType = .handover

		var request = URLRequest(url: url)
		request.networkServiceType = .responsiveData
		request.allowsExpensiveNetworkAccess = true
		request.allowsConstrainedNetworkAccess = true
		request.setValue(UserAgentSettings.value(forSource: nil), forHTTPHeaderField: "User-Agent")

		let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
		_lastReportedPercent = -1
		_progressHandler = { [weak self] progress in
			Task { @MainActor in
				guard let self, case .downloading = self.phase else { return }
				self.phase = .downloading(progress)
			}
		}
		return try await withCheckedThrowingContinuation { continuation in
			_downloadContinuation = continuation
			session.downloadTask(with: request).resume()
		}
	}
}

extension SelfUpdateManager: URLSessionDownloadDelegate {
	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
					didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard totalBytesExpectedToWrite > 0 else { return }
		let percent = Int(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) * 100)
		guard percent != _lastReportedPercent else { return }
		_lastReportedPercent = percent
		_progressHandler?(Double(percent) / 100)
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		let dest = FileManager.default.temporaryDirectory
			.appendingPathComponent("SelfUpdate-\(downloadTask.taskIdentifier).ipa")
		try? FileManager.default.removeItem(at: dest)
		let continuation = _downloadContinuation
		_downloadContinuation = nil
		do {
			try FileManager.default.moveItem(at: location, to: dest)
			continuation?.resume(returning: dest)
		} catch {
			continuation?.resume(throwing: error)
		}
		session.finishTasksAndInvalidate()
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard let error else { return }
		let continuation = _downloadContinuation
		_downloadContinuation = nil
		continuation?.resume(throwing: error)
		session.finishTasksAndInvalidate()
	}
}

private extension Data {
	mutating func append(_ string: String) {
		append(Data(string.utf8))
	}
}
