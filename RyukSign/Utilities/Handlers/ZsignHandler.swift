//
//  ZsignHandler.swift
//  RyukSign
//
//  Created by samara on 17.04.2025.
//

import Foundation
import Zsign
import SideInstallerFFI
import UIKit

final class ZsignHandler {
	var hadError: Error?
	
	private var _appUrl: URL
	private var _options: Options
	private var _certificate: CertificatePair?
	
	init(
		appUrl: URL,
		options: Options = OptionsManager.shared.options,
		cert: CertificatePair? = nil
	) {
		self._appUrl = appUrl
		self._options = options
		self._certificate = cert
	}
	
	func disinject() async throws {
		guard !_options.disInjectionFiles.isEmpty else {
			return
		}
		
		SigningLog.shared.info(.localized("Removing injected dylibs"))

		let bundle = Bundle(url: _appUrl)
		let execPath = _appUrl.appendingPathComponent(bundle?.exec ?? "").relativePath

		if !Zsign.removeDylibs(appExecutable: execPath, using: _options.disInjectionFiles) {
			throw SigningFileHandlerError.disinjectFailed
		}
	}
	
	/// Signs the app bundle with the imported certificate through the Rust
	/// engine (`si_sign_ipa_with_identity`), which replaces the old zsign path.
	/// Profile/UDID checks, bundle ID handling, entitlements (the app's own
	/// file when set, else the profile's) and `removeProvisioning` match the
	/// previous ZsignHandler behaviour.
	func sign() async throws {
		guard let cert = _certificate else {
			throw SigningFileHandlerError.missingCertifcate
		}
		guard
			let p12Path = Storage.shared.getFile(.certificate, from: cert)?.path,
			let provisionPath = Storage.shared.getFile(.provision, from: cert)?.path
		else {
			throw SigningFileHandlerError.missingCertifcate
		}

		let appPath = _appUrl.path
		let password = cert.password ?? ""
		let entitlementsPath = _options.appEntitlementsFile?.path ?? ""
		let removeProvision = _options.removeProvisioning
		let udid = AppleIDSigner.deviceUDID ?? ""

		let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
			var signed: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_sign_ipa_with_identity(
				appPath, p12Path, password, provisionPath, udid, entitlementsPath,
				removeProvision ? 1 : 0, &signed, &error
			)
			if rc == 0 {
				if let signed { si_string_free(signed) }
				return .success(())
			}
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			return .failure(RustEngineError(message: message))
		}.value

		switch result {
		case .success:
			SigningLog.shared.info(.localized("Signed successfully"))
		case .failure(let error):
			SigningLog.shared.error(error.localizedDescription)
			self.hadError = error
		}
	}
	
	func adhocSign() async throws {
		StdoutCapture.shared.start { SigningLog.shared.info($0) }
		defer { StdoutCapture.shared.stop() }

		let _ = Zsign.sign(
			appPath: _appUrl.relativePath,
			entitlementsPath: _options.appEntitlementsFile?.path ?? "",
			adhoc: true,
			removeProvision: _options.removeProvisioning,
			completion: { success in
				if !success {
					self.hadError = SigningFileHandlerError.signFailed
				}
			}
		)
	}
}
