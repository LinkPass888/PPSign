//
//  SpecialAppHandoff.swift
//  PPSign
//
//  SideInstaller-style post-install hand-off for SideStore,
//  LiveContainer+SideStore, and AltStore: pairing file placement and the
//  Account.sideconf certificate hand-off, written into the installed
//  app's container over house_arrest. Certificate injection into the
//  bundle itself already happens inside si_sign_ipa (isideload).
//

import Foundation
import SideInstallerFFI

enum SpecialAppHandoff {
	enum Kind {
		case sideStore
		case liveContainerSideStore
		case altStore
	}

	/// Recognizes known stores by bundle ID (base or base.<teamID>).
	/// LiveContainer only counts when it bundles SideStore.
	static func kind(bundleID: String?, app: AppInfoPresentable) -> Kind? {
		guard let bundleID else { return nil }
		func matches(_ base: String) -> Bool {
			bundleID == base || bundleID.hasPrefix(base + ".")
		}
		if matches("com.SideStore.SideStore") { return .sideStore }
		if matches("com.rileytestut.AltStore"), !bundleID.contains("Beta") { return .altStore }
		if matches("com.kdt.livecontainer") {
			if let dir = Storage.shared.getAppDirectory(for: app),
			   FileManager.default.fileExists(
				atPath: dir.appendingPathComponent("Frameworks/SideStoreApp.framework").path
			   ) {
				return .liveContainerSideStore
			}
			return nil
		}
		return nil
	}

	/// Writes pairing file (+ Account.sideconf for SideStore) into the
	/// installed app. Non-fatal: failures are logged and toasted, the
	/// install itself already succeeded.
	@MainActor
	static func run(app: AppInfoPresentable) async {
		guard let kind = kind(bundleID: app.identifier, app: app),
			  let bundleID = app.identifier else { return }
		let pairingPath = HeartbeatManager.pairingFile()
		guard FileManager.default.fileExists(atPath: pairingPath),
			  let pairing = FileManager.default.contents(atPath: pairingPath) else { return }

		var files: [(path: String, data: Data)] = []
		switch kind {
		case .sideStore:
			files.append(("Documents/ALTPairingFile.mobiledevicepairing", pairing))
		case .liveContainerSideStore:
			files.append(("Documents/SideStore/Documents/ALTPairingFile.mobiledevicepairing", pairing))
		case .altStore:
			if let record = _remotePairingRecord(pairing) {
				files.append(("Documents/ALTPairingFile.plist", record))
			}
		}

		if kind != .altStore, let sideconf = await RustEngine.shared.accountConfig() {
			let path = kind == .sideStore
				? "Documents/Account.sideconf"
				: "Documents/SideStore/Documents/Account.sideconf"
			files.append((path, sideconf))
		}

		guard !files.isEmpty else { return }
		do {
			try await Task.detached(priority: .userInitiated) {
				try _write(files: files, bundleID: bundleID)
			}.value
			Toast.success(.localized("Pairing file handed off"), systemImage: "checkmark.seal.fill")
		} catch {
			Toast.error(
				String.localized("Couldn't hand off the pairing file: %@", arguments: error.localizedDescription),
				duration: .sticky
			)
		}
	}

	/// Extracts the RPPairing record alone as an XML plist (AltStore format).
	private static func _remotePairingRecord(_ pairing: Data) -> Data? {
		guard let plist = try? PropertyListSerialization.propertyList(from: pairing, format: nil),
			  let dict = plist as? [String: Any] else { return nil }
		// Already a bare record.
		if dict["private_key"] != nil {
			return try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
		}
		for key in ["RemotePairing", "remotePairing", "RPPairing"] {
			if let record = dict[key] as? [String: Any] {
				return try? PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
			}
		}
		return nil
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _write(files: [(path: String, data: Data)], bundleID: String) throws {
		var houseArrest: OpaquePointer?
		try HeartbeatManager.shared.connectRSD { house_arrest_client_connect_rsd($0, $1, &houseArrest) }
		guard let houseArrest else {
			throw RustEngineError(message: "house_arrest client was null")
		}
		defer { house_arrest_client_free(houseArrest) }

		var afc: OpaquePointer?
		try _check(house_arrest_vend_container(houseArrest, bundleID, &afc))
		guard let afc else {
			throw RustEngineError(message: "house_arrest AFC client was null")
		}
		defer { afc_client_free(afc) }

		for file in files {
			// Create parent directories.
			var directory = ""
			for component in file.path.split(separator: "/").dropLast() {
				directory += "/" + component
				_ = afc_make_directory(afc, directory)
			}
			var handle: OpaquePointer?
			try _check(afc_file_open(afc, "/" + file.path, AfcWr, &handle))
			guard let handle else { continue }
			let writeError = file.data.withUnsafeBytes { buffer in
				afc_file_write(handle, buffer.bindMemory(to: UInt8.self).baseAddress, file.data.count)
			}
			_ = afc_file_close(handle)
			try _check(writeError)
		}
	}
}

extension RustEngine {
	/// Account.sideconf JSON for SideStore certificate hand-off, or nil
	/// when no Apple ID session / no certificate exists yet.
	func accountConfig() async -> Data? {
		guard let session else { return nil }
		return await Task.detached(priority: .userInitiated) {
			var json: UnsafeMutablePointer<CChar>?
			var error: UnsafeMutablePointer<CChar>?
			let rc = si_account_config(session, &json, &error)
			if let error { si_string_free(error) }
			guard rc == 0, let json else { return nil }
			let data = Data(String(cString: json).utf8)
			si_string_free(json)
			return data
		}.value
	}
}
