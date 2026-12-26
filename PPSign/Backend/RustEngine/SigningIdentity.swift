//  Signing identity choice (certificate vs Apple ID) and per-bundle-ID
//  persistence: an app defaults to the identity it was last signed with.

import Foundation
import UIKit

enum SigningIdentityChoice: Equatable {
	case certificate(uuid: String?)
	case appleID(email: String)

	var storageValue: String {
		switch self {
		case .certificate(let uuid): return "cert:\(uuid ?? "")"
		case .appleID(let email): return "apple:\(email.lowercased())"
		}
	}

	init?(storageValue: String) {
		if storageValue.hasPrefix("cert:") {
			let uuid = String(storageValue.dropFirst("cert:".count))
			self = .certificate(uuid: uuid.isEmpty ? nil : uuid)
		} else if storageValue.hasPrefix("apple:") {
			self = .appleID(email: String(storageValue.dropFirst("apple:".count)))
		} else {
			return nil
		}
	}

	var isAppleID: Bool {
		if case .appleID = self { return true }
		return false
	}
}

enum SigningIdentityStore {
	private static let key = "PPSign.signingIdentityByBundleID"

	static func choice(for bundleID: String?) -> SigningIdentityChoice? {
		guard let bundleID,
			  let map = UserDefaults.standard.dictionary(forKey: key) as? [String: String],
			  let value = map[bundleID]
		else { return nil }
		return SigningIdentityChoice(storageValue: value)
	}

	static func record(_ choice: SigningIdentityChoice, for bundleID: String?) {
		guard let bundleID, !bundleID.isEmpty else { return }
		var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
		map[bundleID] = choice.storageValue
		UserDefaults.standard.set(map, forKey: key)
	}

	/// The identity an app was last signed with, read from the signed records
	/// themselves: no certificate on the record means it was Apple ID signed.
	static func rememberedChoice(
		for bundleID: String?,
		appleIDEmail: String = AppleAccountStore.selected?.email ?? "",
		certificateUUID: String? = nil
	) -> SigningIdentityChoice? {
		guard let bundleID else { return nil }
		return Storage.shared.getAllApps()
			.compactMap { $0 as? Signed }
			.filter { signed in
				guard let id = signed.originalIdentifier ?? signed.identifier else { return false }
				return bundleIDMatches(id, bundleID) || bundleIDMatches(bundleID, id)
			}
			.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
			.first
			.map { signed in
				signed.certificate == nil
					? .appleID(email: appleIDEmail)
					: .certificate(uuid: certificateUUID)
			}
	}

	/// Whether the device already has this app installed under a team suffix
	/// (Apple ID signing installs as `<bundleID>.<TeamID>`), using the cached
	/// device enumeration.
	static func isInstalledWithTeamSuffix(
		_ bundleID: String?,
		in apps: [RustEngine.SideloadedApp] = InstalledAppState.cachedDeviceApps
	) -> Bool {
		guard let bundleID else { return false }
		let teams = AppleAccountStore.accounts.compactMap(\.teamID)
		return apps.contains { deviceApp in
			bundleIDMatches(deviceApp.bundleID, bundleID)
				&& (teams.contains(where: { deviceApp.bundleID.hasSuffix("." + $0) })
					|| (deviceApp.teamID.map(teams.contains) ?? false))
		}
	}
}

// MARK: - Apple ID signing pipeline

enum AppleIDSignerError: LocalizedError {
	case cancelled

	var errorDescription: String? {
		.localized("Cancelled")
	}
}

enum AppleIDSigner {
	// Developer certificate list cache, keyed by account + team. Avoids a
	// network round-trip (and possibly a certificate session sign-in) before
	// every Apple ID signing.
	@MainActor private static var _devCertCache: [String: (certs: [RustEngine.DevCertificate], date: Date)] = [:]
	private static let _devCertTTL: TimeInterval = 300
	private static let _devCertNoSigningTTL: TimeInterval = 15

	@MainActor
	private static func _cachedDevCertificates(_ engine: RustEngine) async -> [RustEngine.DevCertificate]? {
		let account = AppleAccountStore.selected
		let key = "\(account?.email.lowercased() ?? "")|\(account?.teamID ?? "")"
		if let entry = _devCertCache[key] {
			let ttl = entry.certs.contains(where: \.isSigning) ? _devCertTTL : _devCertNoSigningTTL
			if Date().timeIntervalSince(entry.date) < ttl {
				return entry.certs
			}
		}
		guard let certs = try? await engine.devCertificates() else { return nil }
		_devCertCache[key] = (certs, Date())
		return certs
	}

	/// Device UDID for developer-team registration: MobileGestalt first,
	/// then the pairing file.
	static var deviceUDID: String? {
		if let udid = MobileGestalt().getStringForName("UniqueDeviceID"), !udid.isEmpty {
			return udid
		}
		for path in [HeartbeatManager.classicPairingFile(), HeartbeatManager.rsdPairingFile(), HeartbeatManager.pairingFile()] {
			guard let data = FileManager.default.contents(atPath: path),
				  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
			else { continue }
			for key in ["UDID", "UniqueDeviceID", "DeviceID"] {
				if let value = plist[key] as? String, !value.isEmpty { return value }
			}
		}
		return nil
	}

	/// Shows the App ID consumption confirmation when the user's setting asks
	/// for it. Throws `AppleIDSignerError.cancelled` when the user cancels.
	@MainActor
	private static func _confirmAppIDConsumption(bundleID: String, engine: RustEngine) async throws {
		let mode = AppIDQuotaPromptMode.current
		guard mode != .off else { return }
		let quota = try await engine.appIDQuota(bundleID: bundleID)
		guard mode.shouldShow(cost: quota.newIDs.count) else { return }
		let accepted = await SignInPromptPresenter.shared.confirmAppIDQuota(
			AppIDQuotaPrompt(
				newIDs: quota.newIDs,
				available: quota.available,
				max: quota.max,
				nextExpiry: quota.nextExpiry
			)
		)
		guard accepted else { throw AppleIDSignerError.cancelled }
	}

	/// Signs `app` with the signed-in Apple ID through the Rust engine and
	/// registers the result as a Signed library entry, mirroring the
	/// certificate pipeline's layout (Signed/<uuid>/<App>.app).
	/// `confirmAppIDConsumption` is off for self-update: PPSign's own App ID
	/// is already registered by the team that installed it.
	@MainActor
	static func sign(
		_ app: AppInfoPresentable,
		options: Options = OptionsManager.shared.options,
		confirmAppIDConsumption: Bool = true,
		resetLog: Bool = true
	) async throws -> Signed {
		let engine = RustEngine.shared
		let log = SigningLog.shared
		if resetLog {
			log.reset()
		}
		log.info(.localized("Preparing to sign %@", arguments: app.name ?? .localized("app")))

		// Whether the copy being signed still carries its Watch folder, so a
		// failure can point at the "Remove Watch Placeholder" option.
		var watchLeft = false

		do {
			guard engine.hasSession else {
				throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
			}
			guard let sourceURL = Storage.shared.getAppDirectory(for: app) else {
				throw RustEngineError(message: .localized("App bundle not found"))
			}
			log.info("Source bundle located: \(sourceURL.lastPathComponent)")

			// Ask before signing: how many App IDs Apple would register for this
			// app, and whether the team has enough left.
			if confirmAppIDConsumption, let bundleID = Bundle(url: sourceURL)?.bundleIdentifier ?? app.identifier {
				log.info("Checking App ID quota for \(bundleID)...")
				try await _confirmAppIDConsumption(bundleID: bundleID, engine: engine)
				log.info("App ID quota confirmed")
			}

			// Like SideInstaller: when the team already has a certificate but
			// its key isn't here, get it from SideStore instead of asking
			// Apple for another certificate.
			log.info("Checking development certificates...")
			if let certs = await _cachedDevCertificates(engine),
			   !certs.isEmpty, !certs.contains(where: \.isSigning) {
				log.info("Existing certificate lacks local key; requesting handoff from SideStore")
				// Re-check next time so the certificate shared from SideStore is picked up.
				_devCertCache.removeAll()
				let template = "ppsign://certificate?data=$(BASE64_CERT)&password=$(PASSWORD)"
					.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
				if let url = URL(string: "sidestore://certificate?callback_template=\(template)"),
				   await UIApplication.shared.open(url) {
					throw RustEngineError(message: .localized("This Apple ID already has a certificate. Confirm in SideStore to share it, then sign again — PPSign will use that certificate instead of creating a new one."))
				}
			}

			let uuid = UUID().uuidString
			let workDir = FileManager.default.temporaryDirectory
				.appendingPathComponent("PPSignAppleID_\(uuid)", isDirectory: true)
			let copied = workDir.appendingPathComponent(sourceURL.lastPathComponent)
			let removeWatch = options.removeWatchApp
			let removeExtensions = options.removeExtensions
			defer {
				Task.detached(priority: .utility) {
					try? FileManager.default.removeItem(at: workDir)
				}
			}

			// Copying and Watch removal touch the whole bundle; keep them off the main actor.
			let watchResult = try await Task.detached(priority: .userInitiated) { () -> (left: Bool, removed: Bool, removedExtensions: Bool) in
				let fm = FileManager.default
				try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
				try fm.cloneOrCopyItem(at: sourceURL, to: copied)
				let watch = copied.appendingPathComponent("Watch")
				var hadWatch = fm.fileExists(atPath: watch.path)
				var removed = false
				var removedExtensions = false
				if removeWatch, hadWatch {
					try fm.removeItem(at: watch)
					hadWatch = false
					removed = true
				}
				if removeExtensions {
					for name in ["PlugIns", "Extensions", "Watch"] {
						let target = copied.appendingPathComponent(name)
						if fm.fileExists(atPath: target.path) {
							try fm.removeItem(at: target)
							removedExtensions = true
						}
					}
					hadWatch = false
				}
				return (hadWatch, removed, removedExtensions)
			}.value
			watchLeft = watchResult.left
			log.info(.localized("Copied app bundle"))
			if watchResult.removed {
				log.info(.localized("Removing Watch app"))
			}
			if watchResult.removedExtensions {
				log.info(.localized("Removing app extensions"))
			}

			let signedPath = try await engine.signIPA(
				at: copied.path,
				udid: deviceUDID,
				deviceName: UIDevice.current.name,
				log: { line in log.info(line) }
			)
			log.success(.localized("Signed successfully"))

			let destinationDir = FileManager.default.signed(uuid)
			let signedURL = URL(fileURLWithPath: signedPath)
			let destination = destinationDir.appendingPathComponent(signedURL.lastPathComponent)

			// Moving and reading the signed bundle are disk work too.
			let bundleInfo = try await Task.detached(priority: .userInitiated) {
				let fm = FileManager.default
				try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
				try fm.moveItem(at: signedURL, to: destination)
				let bundle = Bundle(url: destination)
				return (bundle?.name, bundle?.bundleIdentifier, bundle?.version, bundle?.iconFileName)
			}.value

			let signed = await withCheckedContinuation { (continuation: CheckedContinuation<Signed, Never>) in
				Storage.shared.addSigned(
					uuid: uuid,
					certificate: nil,
					appName: bundleInfo.0,
					appIdentifier: bundleInfo.1,
					originalAppIdentifier: app.originalIdentifier ?? app.identifier,
					appVersion: bundleInfo.2,
					appIcon: bundleInfo.3,
					appDescription: app.appDescription
				) { signed in
					AppOrigins.shared.copy(from: app.uuid, to: uuid)
					continuation.resume(returning: signed)
				}
			}
			InstallHistory.shared.record(signed, .signed)
			return signed
		} catch {
			if error is AppleIDSignerError { throw error }
			log.recordFailure(error)
			if watchLeft {
				log.error(ErrorSummary.watchPlaceholderHint)
			}
			throw error
		}
	}
}
