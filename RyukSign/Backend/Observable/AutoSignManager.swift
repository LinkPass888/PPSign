//
//  AutoSignManager.swift
//  RyukSign
//
//  Created by Ryuk on 24.08.2026.
//

import Foundation
import SwiftUI

@MainActor
final class AutoSignManager {
	static let shared = AutoSignManager()

	static let enabledKey = "Feather.autoSignAfterImport"

	private var _tail: Task<Void, Never> = Task {}

	private init() {}

	nonisolated static var isEnabled: Bool {
		UserDefaults.standard.bool(forKey: enabledKey)
	}

	/// True when the saved options can produce a signed app without asking anything.
	nonisolated static var canSign: Bool {
		OptionsManager.shared.options.signingOption != .default || _certificate() != nil
	}

	/// One app at a time. Signing is memory heavy and `SigningLog` is a single shared console.
	func sign(_ app: AppInfoPresentable, installs: Bool) async -> Result<Signed, Error> {
		let previous = _tail
		let job = Task { () -> Result<Signed, Error> in
			await previous.value
			return await Self._perform(app, installs: installs)
		}

		_tail = Task { _ = await job.value }
		return await job.value
	}

	private static func _perform(_ app: AppInfoPresentable, installs: Bool) async -> Result<Signed, Error> {
		let options = Options.batchBase.resolved(for: app)
		let certificate = _certificate()

		// No signing history for this app: ask which identity to use.
		// Signing history is the Signed records themselves: no
		// certificate on the record means it was Apple ID signed.
		let historyID = app.originalIdentifier ?? app.identifier
		var choice: SigningIdentityChoice? = Storage.shared.getAllApps()
			.compactMap { $0 as? Signed }
			.filter { signed in
				guard let historyID, let id = signed.originalIdentifier ?? signed.identifier else { return false }
				return id == historyID || id.hasPrefix(historyID + ".") || historyID.hasPrefix(id + ".")
			}
			.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
			.first
			.map { $0.certificate == nil ? .appleID(email: AppleAccountStore.selected?.email ?? "") : .certificate(uuid: nil) }
		if choice == nil, let historyID,
		   let data = UserDefaults.standard.data(forKey: "PPSign.cachedDeviceApps"),
		   let apps = try? JSONDecoder().decode([RustEngine.SideloadedApp].self, from: data) {
			let teams = AppleAccountStore.accounts.compactMap(\.teamID)
			if apps.contains(where: { app in
				(app.bundleID == historyID || app.bundleID.hasPrefix(historyID + "."))
					&& (teams.contains(where: { app.bundleID.hasSuffix("." + $0) })
						|| (app.teamID.map(teams.contains) ?? false))
			}) {
				choice = .appleID(email: AppleAccountStore.selected?.email ?? "")
			}
		}
		if choice == nil {
			choice = await _askIdentity(app)
			guard let choice else { return .failure(AutoSignError.cancelled) }
		}

		if choice?.isAppleID == true {
			do {
				let signed = try await AppleIDSigner.sign(app, options: options)
				Storage.shared.deleteApp(for: app)
				if installs { InstallQueue.shared.enqueue(signed) }
				return .success(signed)
			} catch {
				return .failure(error)
			}
		}

		guard options.signingOption != .default || certificate != nil else {
			return .failure(AutoSignError.noCertificate)
		}

		let result = await withCheckedContinuation { continuation in
			FR.signPackageFile(app, using: options, icon: nil, certificate: certificate, escapeReview: .hold) {
				continuation.resume(returning: $0)
			}
		}

		guard case .success(let signed) = result else { return result }

		// The unsigned copy only existed to feed the signer.
		Storage.shared.deleteApp(for: app)

		if installs {
			InstallQueue.shared.enqueue(signed)
		}

		return result
	}

	@MainActor
	private static func _askIdentity(_ app: AppInfoPresentable) async -> SigningIdentityChoice? {
		await withCheckedContinuation { continuation in
			let alert = UIAlertController(
				title: app.name ?? .localized("app"),
				message: .localized("No signing history for this app. Sign with your Apple ID or a certificate?"),
				preferredStyle: .alert
			)
			alert.addAction(UIAlertAction(title: .localized("Apple ID"), style: .default) { _ in
				continuation.resume(returning: .appleID(email: AppleAccountStore.selected?.email ?? ""))
			})
			alert.addAction(UIAlertAction(title: .localized("Certificate"), style: .default) { _ in
				continuation.resume(returning: .certificate(uuid: nil))
			})
			alert.addAction(UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in
				continuation.resume(returning: nil)
			})
			var top = UIApplication.shared.connectedScenes
				.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.first
			while let presented = top?.presentedViewController { top = presented }
			guard let top else { continuation.resume(returning: nil); return }
			top.present(alert, animated: true)
		}
	}

	nonisolated private static func _certificate() -> CertificatePair? {
		Storage.shared.selectedCertificate
	}
}

extension AutoSignManager {
	enum Action: String, CaseIterable {
		case keep, sign, install

		static var current: Self {
			guard isEnabled else { return .keep }
			return OptionsManager.shared.options.post_installAppAfterSigned ? .install : .sign
		}

		var title: String {
			switch self {
			case .keep: .localized("Add to Library")
			case .sign: .localized("Sign")
			case .install: .localized("Sign & Install")
			}
		}

		var systemImage: String {
			switch self {
			case .keep: "square.and.arrow.down"
			case .sign: "signature"
			case .install: "square.and.arrow.down.on.square"
			}
		}
	}
}

enum AutoSignError: LocalizedError {
	case noCertificate, cancelled

	var errorDescription: String? {
		switch self {
		case .noCertificate: return .localized("Auto sign needs a certificate. Import one in Settings, or turn auto sign off.")
		case .cancelled: return .localized("Cancelled")
		}
	}
}
