//
//  SigningIdentity.swift
//  PPSign
//
//  Signing identity choice (certificate vs Apple ID) and per-bundle-ID
//  persistence: an app defaults to the identity it was last signed with.
//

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
}

// MARK: - Apple ID signing pipeline

enum AppleIDSigner {
	/// Device UDID for developer-team registration: MobileGestalt first,
	/// then the pairing file.
	static var deviceUDID: String? {
		if let udid = MobileGestalt().getStringForName("UniqueDeviceID"), !udid.isEmpty {
			return udid
		}
		let path = HeartbeatManager.pairingFile()
		if let data = FileManager.default.contents(atPath: path),
		   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
			for key in ["UDID", "UniqueDeviceID", "DeviceID"] {
				if let value = plist[key] as? String, !value.isEmpty { return value }
			}
		}
		return nil
	}

	/// Signs `app` with the signed-in Apple ID through the Rust engine and
	/// registers the result as a Signed library entry, mirroring the
	/// certificate pipeline's layout (Signed/<uuid>/<App>.app).
	@MainActor
	static func sign(_ app: AppInfoPresentable, options: Options = OptionsManager.shared.options) async throws -> Signed {
		let engine = RustEngine.shared
		let log = SigningLog.shared
		log.reset()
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

			// Like SideInstaller: when the team already has a certificate but
			// its key isn't here, get it from SideStore instead of asking
			// Apple for another certificate.
			if let certs = try? await engine.devCertificates(),
			   !certs.isEmpty, !certs.contains(where: \.isSigning) {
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
			try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
			defer { try? FileManager.default.removeItem(at: workDir) }

			let copied = workDir.appendingPathComponent(sourceURL.lastPathComponent)
			try FileManager.default.copyItem(at: sourceURL, to: copied)
			log.info(.localized("Copied app bundle"))

			let watch = copied.appendingPathComponent("Watch")
			watchLeft = FileManager.default.fileExists(atPath: watch.path)
			if options.removeWatchApp, watchLeft {
				log.info(.localized("Removing Watch app"))
				try FileManager.default.removeItem(at: watch)
				watchLeft = false
			}

			let signedPath = try await engine.signIPA(
				at: copied.path,
				udid: deviceUDID,
				deviceName: UIDevice.current.name
			)
			log.success(.localized("Signed successfully"))

			let destinationDir = FileManager.default.signed(uuid)
			try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
			let destination = destinationDir.appendingPathComponent(URL(fileURLWithPath: signedPath).lastPathComponent)
			try FileManager.default.moveItem(at: URL(fileURLWithPath: signedPath), to: destination)

			let bundle = Bundle(url: destination)
			let signed = await withCheckedContinuation { (continuation: CheckedContinuation<Signed, Never>) in
				Storage.shared.addSigned(
					uuid: uuid,
					certificate: nil,
					appName: bundle?.name,
					appIdentifier: bundle?.bundleIdentifier,
					originalAppIdentifier: app.originalIdentifier ?? app.identifier,
					appVersion: bundle?.version,
					appIcon: bundle?.iconFileName,
					appDescription: app.appDescription
				) { signed in
					AppOrigins.shared.copy(from: app.uuid, to: uuid)
					continuation.resume(returning: signed)
				}
			}
			InstallHistory.shared.record(signed, .signed)
			return signed
		} catch {
			log.recordFailure(error)
			if watchLeft {
				log.error(ErrorSummary.watchPlaceholderHint)
			}
			throw error
		}
	}
}
