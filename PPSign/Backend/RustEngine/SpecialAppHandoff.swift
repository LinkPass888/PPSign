//  SideInstaller-style post-install hand-off for SideStore,
//  LiveContainer+SideStore, and AltStore: pairing file placement and the
//  Account.sideconf certificate hand-off, written into the installed
//  app's container over house_arrest. Certificate injection into the
//  bundle itself already happens inside si_sign_ipa (isideload).

import Foundation
import SideInstallerFFI

enum SpecialAppHandoff {
	enum Kind {
		case sideStore
		case liveContainerSideStore
		case altStore
	}

	/// The serial number PPSign makes its anisette identities with (isideload's
	/// `PROVISIONING_SERIAL`). Since December 2026 Apple refuses most identities
	/// made without one (-29004); SideStore's users get past that by saving one
	/// (SideStore #1862). iLoader 2.4.9 sends the same.
	private static let anisetteSerialNumber = "C02000010000"
	/// The one PPSign's older builds used. Since 2027-01-01 Apple answers every
	/// sign-in that sends it with -20970, whatever the address, so it's never
	/// left in SideStore or given to it.
	private static let retiredAnisetteSerialNumber = "C02000000000"

	/// Recognizes known stores by bundle ID (base or base.<teamID>).
	/// LiveContainer only counts when it bundles SideStore.
	static func kind(bundleID: String?, app: AppInfoPresentable) -> Kind? {
		guard let bundleID else { return nil }
		func matches(_ base: String) -> Bool {
			bundleIDMatches(bundleID, base)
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
		guard let pairing = HeartbeatManager.mergedPairingData() else { return }

		var files: [(path: String, data: Data)] = []
		var prefsEdits: [(path: String, edit: ([String: Any]) -> [String: Any])] = []
		var sideconf: Data?
		if kind != .altStore, Self._importsSideconfSilently(app: app) {
			sideconf = await RustEngine.shared.accountConfig()
		}
		switch kind {
		case .sideStore, .liveContainerSideStore:
			let prefix = kind == .sideStore ? "Documents/" : "Documents/SideStore/Documents/"
			files.append((prefix + "ALTPairingFile.mobiledevicepairing", pairing))
			// Newer SideStore builds: one file per protocol, plus the
			// settings its own import writes (SideInstaller parity).
			if let records = Self._split(pairing), let active = records.activeProtocol {
				if let lockdown = records.lockdown {
					files.append((prefix + "PairingFile_Lockdown.plist", lockdown))
				}
				if let remote = records.remote {
					files.append((prefix + "PairingFile_RemoteRP.plist", remote))
				}
				let prefsPath = kind == .sideStore
					? "Library/Preferences/\(bundleID).plist"
					: "Documents/SideStore/Library/Preferences/com.SideStore.SideStore.plist"
				prefsEdits.append((prefsPath, { prefs in
					var prefs = prefs
					prefs["isPairingReset"] = false
					prefs["activePairingProtocol"] = active
					Self._applyAnisetteSettings(to: &prefs, accountConfig: sideconf)
					return prefs
				}))
			}
		case .altStore:
			if let record = _remotePairingRecord(pairing) {
				files.append(("Documents/ALTPairingFile.plist", record))
			}
		}

		if let sideconf {
			let path = kind == .sideStore
				? "Documents/Account.sideconf"
				: "Documents/SideStore/Documents/Account.sideconf"
			files.append((path, sideconf))
		}

		guard !files.isEmpty else { return }
		do {
			try await Task.detached(priority: .userInitiated) {
				try _write(files: files, prefsEdits: prefsEdits, bundleID: bundleID)
			}.value
			Toast.success(.localized("Pairing file handed off"), systemImage: "checkmark.seal.fill")
		} catch {
			Toast.error(
				String.localized("Couldn't hand off the pairing file: %@", arguments: error.localizedDescription),
				duration: .sticky
			)
		}
	}

	/// The RPPairing record alone (AltStore format), cut to the remote
	/// keys; nil without a complete record.
	private static func _remotePairingRecord(_ pairing: Data) -> Data? {
		_split(pairing)?.remote
	}

	/// Records split per protocol, as SideStore nightly 0.7.0-20260920+
	/// reads them.
	private struct _Records {
		var lockdown: Data?
		var remote: Data?
		var activeProtocol: String? {
			if lockdown != nil { return "lockdown" }
			if remote != nil { return "rppairing" }
			return nil
		}
	}

	private static func _split(_ pairing: Data) -> _Records? {
		guard let plist = try? PropertyListSerialization.propertyList(from: pairing, format: nil),
			  let dict = plist as? [String: Any] else { return nil }
		let remoteKeys: Set<String> = ["private_key", "public_key", "identifier", "alt_irk"]
		let requiredLockdown = [
			"WiFiMACAddress", "SystemBUID", "RootPrivateKey", "HostPrivateKey", "HostID",
			"RootCertificate", "UDID", "EscrowBag", "HostCertificate", "DeviceCertificate",
		]
		let lockdownDict = dict.filter { !remoteKeys.contains($0.key) }
		let remoteDict = dict.filter { remoteKeys.contains($0.key) }
		func xml(_ dict: [String: Any]) -> Data? {
			try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
		}
		return _Records(
			lockdown: requiredLockdown.allSatisfy { lockdownDict[$0] != nil } ? xml(lockdownDict) : nil,
			remote: ["private_key", "public_key", "identifier"].allSatisfy { remoteDict[$0] != nil }
				? xml(remoteDict) : nil
		)
	}

	/// SideStore anisette settings its users sign in with (SideInstaller
	/// parity): on-device anisette and rotation off, a macOS-ADI server,
	/// client info spelled "Mac OS X". A macOS-ADI or pool server already
	/// picked, and usable client info, are kept. `accountConfig` is the
	/// `Account.sideconf` SideStore is given, nil for none.
	private static func _applyAnisetteSettings(to prefs: inout [String: Any], accountConfig: Data?) {
		prefs["useOnDeviceAnisette"] = false
		prefs["disableAnisetteRotation"] = true
		let macADIHosts: Set<String> = [
			"new.ani.sidestore.io", "mac-ani.jkcoxson.com", "ani.iloader.app",
			"ani3.stikstore.app", "ani2.iloader.app", "ani.jkcoxson.com",
			"ani2.stikstore.app",
		]
		let picked = (prefs["menuAnisetteURL"] as? String) ?? ""
		let host = URL(string: picked)?.host?.lowercased() ?? ""
		if !macADIHosts.contains(host), host != "anisette.lillq.me" {
			prefs["menuAnisetteURL"] = "https://new.ani.sidestore.io"
		}
		if !_keepsClientInfo(prefs["customAnisetteClientInfo"] as? String ?? "") {
			prefs["customAnisetteClientInfo"] =
				"<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
			prefs["customAnisetteUserAgent"] = "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)"
		}
		let savedSerial = prefs["customAnisetteSerialNumber"] as? String ?? ""
		let retired = savedSerial == retiredAnisetteSerialNumber
		if savedSerial.isEmpty || retired {
			if let serial = _serialToSave(in: prefs, accountConfig: accountConfig) {
				prefs["customAnisetteSerialNumber"] = serial
			} else if retired {
				prefs.removeValue(forKey: "customAnisetteSerialNumber")
			}
		}
	}

	/// The serial number to save in SideStore, nil to leave it with none, so
	/// that it signs in with the one its anisette identity was made with.
	///
	/// An identity handed over in `Account.sideconf` says which that is; one
	/// from before PPSign made identities with a serial number has none. With
	/// nothing handed over SideStore makes its own, and needs
	/// `anisetteSerialNumber` for it. One opened before (`firstLaunch`) may
	/// already be signed in with an identity made without, so it's left alone,
	/// unless it has the retired serial; a new one signs out when it first starts.
	private static func _serialToSave(in prefs: [String: Any], accountConfig: Data?) -> String? {
		guard let accountConfig else {
			let retired = prefs["customAnisetteSerialNumber"] as? String == retiredAnisetteSerialNumber
			return prefs["firstLaunch"] == nil || retired ? anisetteSerialNumber : nil
		}
		let fields = (try? JSONSerialization.jsonObject(with: accountConfig)) as? [String: Any]
		let serial = fields?["anisetteSerialNumber"] as? String
		// That of a sign-in saved by an older PPSign.
		return serial == retiredAnisetteSerialNumber ? anisetteSerialNumber : serial
	}

	private static func _keepsClientInfo(_ saved: String) -> Bool {
		guard let marker = saved.range(of: "<Mac OS X;") else { return false }
		let version = saved[marker.upperBound...].prefix { $0 != ";" && $0 != ">" }
		let parts = version.split(separator: ".").map { Int($0.trimmingCharacters(in: .whitespaces)) }
		guard let major = parts.first ?? nil else { return false }
		let minor = parts.count > 1 ? (parts[1] ?? 0) : 0
		return (major, minor) >= (10, 13)
	}

	/// Builds whose importer prompts for a file password carry the
	/// `acctFileChecksum` key; those get no sideconf (SideInstaller parity).
	private static func _importsSideconfSilently(app: AppInfoPresentable) -> Bool {
		guard let dir = Storage.shared.getAppDirectory(for: app) else { return false }
		let framework = dir.appendingPathComponent("Frameworks/SideStoreApp.framework")
		for bundle in [framework, dir] {
			guard let plist = NSDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")),
				  let id = plist["CFBundleIdentifier"] as? String,
				  id.hasPrefix("com.SideStore.SideStore"),
				  let name = plist["CFBundleExecutable"] as? String
			else { continue }
			let exec = bundle.appendingPathComponent(name)
			guard let binary = try? Data(contentsOf: exec, options: .mappedIfSafe) else { return false }
			return binary.range(of: Data("acctFileChecksum".utf8)) == nil
		}
		return false
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _write(
		files: [(path: String, data: Data)],
		prefsEdits: [(path: String, edit: ([String: Any]) -> [String: Any])],
		bundleID: String
	) throws {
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

		func writeFile(_ path: String, _ data: Data) throws {
			var directory = ""
			for component in path.split(separator: "/").dropLast() {
				directory += "/" + component
				_ = afc_make_directory(afc, directory)
			}
			var handle: OpaquePointer?
			try _check(afc_file_open(afc, "/" + path, AfcWr, &handle))
			guard let handle else { return }
			let writeError = data.withUnsafeBytes { buffer in
				afc_file_write(handle, buffer.bindMemory(to: UInt8.self).baseAddress, data.count)
			}
			_ = afc_file_close(handle)
			try _check(writeError)
		}

		for file in files {
			try writeFile(file.path, file.data)
		}

		// Preferences: read, edit, write beside, rename over — an in-place
		// rewrite keeps the inode cfprefsd cached.
		for prefs in prefsEdits {
			var dict: [String: Any] = [:]
			var handle: OpaquePointer?
			if afc_file_open(afc, "/" + prefs.path, AfcRdOnly, &handle) == nil, let handle {
				var data: UnsafeMutablePointer<UInt8>?
				var length = 0
				if afc_file_read_entire(handle, &data, &length) == nil, let data, length > 0 {
					let existing = Data(bytes: data, count: length)
					if let parsed = try? PropertyListSerialization.propertyList(
						from: existing, format: nil
					) as? [String: Any] {
						dict = parsed
					}
				}
				if let data { afc_file_read_data_free(data, length) }
				_ = afc_file_close(handle)
			}
			let edited = prefs.edit(dict)
			let data = try PropertyListSerialization.data(
				fromPropertyList: edited, format: .binary, options: 0
			)
			let staging = prefs.path + ".ppsign"
			try writeFile(staging, data)
			try _check(afc_rename_path(afc, "/" + staging, "/" + prefs.path))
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
