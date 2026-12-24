//
//  JITDeveloperDiskImage.swift
//  PPSign
//
//  Puts the Developer Disk Image (debugserver) on this iPhone before a JIT
//  session takes its RSD handshake: iOS 26.4+ installs it as a Cryptex1
//  through cryptexd, older systems mount the personalized image through the
//  image mounter. The image is downloaded on demand into Caches and kept
//  there, so later JIT runs skip the download.
//

import Foundation
import SideInstallerFFI

enum JITDeveloperDiskImage {

	enum Variant: CaseIterable {
		/// Mounted by `image_mounter`. Its build identities name specific
		/// chips, so newer iPhones aren't covered by it.
		case personalized
		/// Installed by cryptexd as a Cryptex1. Its build identity names no
		/// device (`Cryptex1,UseProductClass`), so newer iPhones take it too.
		case cryptex

		/// The mirror's folder for this form.
		fileprivate var folder: String {
			switch self {
			case .personalized: "Xcode_iOS_DDI_Personalized"
			case .cryptex: "Xcode_iOS_DDI_Cryptex"
			}
		}

		/// Files of the mirror's folder (same name remotely and locally). The
		/// mirror rewrote the cryptex's BuildManifest.plist to name these, so
		/// the folder loads as a Restore directory as it is.
		fileprivate var files: [String] {
			switch self {
			case .personalized:
				["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
			case .cryptex:
				["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache",
				 "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
			}
		}

		fileprivate var directory: URL {
			switch self {
			case .personalized:
				URL.cachesDirectory.appendingPathComponent("DDI", isDirectory: true)
			case .cryptex:
				URL.cachesDirectory.appendingPathComponent("DDI-Cryptex", isDirectory: true)
			}
		}

		fileprivate var logName: String {
			switch self {
			case .personalized: "personalized image"
			case .cryptex: "cryptex"
			}
		}
	}

	/// From iOS 26.4 the image goes on as a cryptex, as StikDebug installs it.
	private static var installsAsCryptex: Bool {
		ProcessInfo.processInfo.isOperatingSystemAtLeast(
			OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)
		)
	}

	/// The forms to try on this iOS, best first: from 26.4 the cryptex, with
	/// the personalized image as fallback for an iPhone its identities cover.
	private static var variants: [Variant] {
		installsAsCryptex ? [.cryptex, .personalized] : [.personalized]
	}

	// MARK: - Prepare

	/// Makes sure this iPhone has the Developer Disk Image (debugserver) on
	/// it. Checks the device first; when it's missing, downloads the image
	/// into Caches if needed and installs/mounts it. Reports each step to
	/// `onProgress` for the UI.
	static func prepare(onProgress: @escaping @Sendable (JITProgressStep) -> Void = { _ in }) throws {
		onProgress(.checkingDeveloperDiskImage)
		if let present = try presentImage() {
			FileLogger.log("JIT: DDI already mounted (\(present))", category: "jit")
			return
		}

		var firstFailure: Error?
		for (index, variant) in variants.enumerated() {
			do {
				if !isDownloaded(variant) {
					FileLogger.log("JIT: downloading DDI (\(variant.logName))…", category: "jit")
					try downloadMissing(variant, onProgress: onProgress)
					FileLogger.log("JIT: DDI downloaded (\(variant.logName))", category: "jit")
				}
				onProgress(.mountingDeveloperDiskImage)
				let tunnel = try openTunnel(withHeartbeat: true)
				defer { tunnel.close() }
				switch variant {
				case .cryptex:
					let version = try installCryptex(adapter: tunnel.adapter, handshake: tunnel.handshake)
					FileLogger.log("JIT: DDI mounted as cryptex\(version.isEmpty ? "" : " (\(version))")", category: "jit")
				case .personalized:
					try mountPersonalized(adapter: tunnel.adapter, handshake: tunnel.handshake)
					FileLogger.log("JIT: DDI mounted (personalized image)", category: "jit")
				}
				return
			} catch is CancellationError {
				throw CancellationError()
			} catch {
				if firstFailure == nil { firstFailure = error }
				if index + 1 < variants.count {
					FileLogger.log("JIT: DDI didn't go on as \(variant.logName) (\(describe(error))); trying \(variants[index + 1].logName)", category: "jit")
				} else {
					FileLogger.log("JIT: DDI didn't go on as \(variant.logName) (\(describe(error)))", category: "jit")
				}
			}
		}
		throw firstFailure ?? RustEngineError(message: "Couldn't mount the developer disk image")
	}

	// MARK: - Tunnel

	private struct Tunnel {
		let adapter: HeartbeatManager.AdapterHandle
		let handshake: HeartbeatManager.RsdHandshakeHandle
		let heartbeat: RSDHeartbeat?

		func close() {
			heartbeat?.stop()
			rsd_handshake_free(handshake)
			adapter_free(adapter)
		}
	}

	/// Opens a short-lived tunnel of its own for the DDI calls. With
	/// `withHeartbeat`, the RSD heartbeat answers so a longer mount isn't cut
	/// off.
	private static func openTunnel(withHeartbeat: Bool) throws -> Tunnel {
		let tunnel = try HeartbeatManager.shared.openDedicatedRSDTunnel()
		let heartbeat = withHeartbeat
			? HeartbeatManager.shared._startRSDHeartbeat(
				adapter: tunnel.adapter,
				handshake: tunnel.handshake,
				label: "DDI heartbeat"
			)
			: nil
		return Tunnel(adapter: tunnel.adapter, handshake: tunnel.handshake, heartbeat: heartbeat)
	}

	// MARK: - Presence

	/// What developer disk image the device has, for the log, or nil when it
	/// has none. From iOS 26.4 cryptexd is asked first; the image mounter
	/// decides otherwise. When the image mounter can't be asked but cryptexd
	/// answered that there's none, there's none.
	private static func presentImage() throws -> String? {
		let tunnel = try openTunnel(withHeartbeat: false)
		defer { tunnel.close() }

		var cryptexAnswered = false
		var cryptexFailure: Error?
		if installsAsCryptex {
			do {
				if let version = try installedCryptexVersion(adapter: tunnel.adapter, handshake: tunnel.handshake) {
					return version.isEmpty ? "cryptex" : "cryptex \(version)"
				}
				cryptexAnswered = true
			} catch {
				cryptexFailure = error
				FileLogger.log("JIT: cryptexd didn't say whether the DDI is installed (\(describe(error)))", category: "jit")
			}
		}

		do {
			let count = try mountedImageCount(adapter: tunnel.adapter, handshake: tunnel.handshake)
			return count > 0 ? "\(count) image(s) mounted" : nil
		} catch {
			if cryptexAnswered { return nil }
			throw cryptexFailure ?? error
		}
	}

	/// The version of the DeveloperDiskImage cryptex installed on the device,
	/// nil when there's none.
	private static func installedCryptexVersion(adapter: OpaquePointer, handshake: OpaquePointer) throws -> String? {
		var installed: UnsafeMutablePointer<InstalledCryptexC>?
		try check(cryptexd_installed_ddi(adapter, handshake, &installed), "cryptexd_installed_ddi")
		guard let installed else { return nil }
		defer { cryptexd_free_installed_cryptex(installed) }
		return installed.pointee.version.map { String(cString: $0) } ?? ""
	}

	/// How many developer images the image mounter has mounted.
	private static func mountedImageCount(adapter: OpaquePointer, handshake: OpaquePointer) throws -> Int {
		var client: OpaquePointer?
		try check(image_mounter_connect_rsd(adapter, handshake, &client), "image_mounter_connect_rsd")
		guard let client else { throw RustEngineError(message: "image mounter client was null") }
		defer { image_mounter_free(client) }

		var devices: UnsafeMutablePointer<plist_t?>?
		var count = 0
		try check(image_mounter_copy_devices(client, &devices, &count), "image_mounter_copy_devices")
		if let devices {
			for index in 0..<count { plist_free(devices[index]) }
			idevice_data_free(
				UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
				UInt(count * MemoryLayout<plist_t?>.stride)
			)
		}
		return count
	}

	// MARK: - Mount

	/// Installs the DeveloperDiskImage cryptex from its Restore directory via
	/// cryptexd (`cryptexd_install_ddi` handles personalization end to end).
	/// Returns the installed cryptex's version.
	private static func installCryptex(adapter: OpaquePointer, handshake: OpaquePointer) throws -> String {
		var assets: OpaquePointer?
		try check(
			Variant.cryptex.directory.path.withCString { cryptex1_assets_load($0, &assets) },
			"loading the DDI cryptex"
		)
		guard let assets else { throw RustEngineError(message: "DDI cryptex assets were null") }
		defer { cryptex1_assets_free(assets) }

		var installed: UnsafeMutablePointer<InstalledCryptexC>?
		try check(cryptexd_install_ddi(adapter, handshake, assets, &installed), "installing the DDI cryptex")
		guard let installed else { return "" }
		defer { cryptexd_free_installed_cryptex(installed) }
		return installed.pointee.version.map { String(cString: $0) } ?? ""
	}

	/// Mounts the personalized developer disk image: reads UniqueChipID from
	/// lockdownd, then sends the image, trust cache and manifest to the image
	/// mounter over the RSD tunnel.
	private static func mountPersonalized(adapter: OpaquePointer, handshake: OpaquePointer) throws {
		let directory = Variant.personalized.directory
		// Mapped, not read: the image is tens of megabytes.
		let image = try Data(contentsOf: directory.appendingPathComponent("Image.dmg"), options: .mappedIfSafe)
		let trustcache = try Data(contentsOf: directory.appendingPathComponent("Image.dmg.trustcache"), options: .mappedIfSafe)
		let manifest = try Data(contentsOf: directory.appendingPathComponent("BuildManifest.plist"), options: .mappedIfSafe)
		guard !image.isEmpty, !trustcache.isEmpty, !manifest.isEmpty else {
			throw RustEngineError(message: "developer disk image files are empty — download them again")
		}

		let chipID = try uniqueChipID(adapter: adapter, handshake: handshake)

		var client: OpaquePointer?
		try check(image_mounter_connect_rsd(adapter, handshake, &client), "image_mounter_connect_rsd")
		guard let client else { throw RustEngineError(message: "image mounter client was null") }
		defer { image_mounter_free(client) }

		let error = image.withUnsafeBytes { img in
			trustcache.withUnsafeBytes { tc in
				manifest.withUnsafeBytes { man in
					image_mounter_mount_personalized_rsd(
						client, adapter, handshake,
						img.bindMemory(to: UInt8.self).baseAddress, image.count,
						tc.bindMemory(to: UInt8.self).baseAddress, trustcache.count,
						man.bindMemory(to: UInt8.self).baseAddress, manifest.count,
						nil, chipID
					)
				}
			}
		}
		try check(error, "mounting the personalized DDI")
	}

	/// The device's UniqueChipID, which personalizing the image is keyed on.
	private static func uniqueChipID(adapter: OpaquePointer, handshake: OpaquePointer) throws -> UInt64 {
		var client: OpaquePointer?
		try check(lockdownd_connect_rsd(adapter, handshake, &client), "lockdownd_connect_rsd")
		guard let client else { throw RustEngineError(message: "lockdownd client was null") }
		defer { lockdownd_client_free(client) }

		var value: plist_t?
		try check(
			"UniqueChipID".withCString { lockdownd_get_value(client, $0, nil, &value) },
			"lockdownd_get_value(UniqueChipID)"
		)
		guard let value else { throw RustEngineError(message: "device reported no UniqueChipID") }
		defer { plist_free(value) }

		var chipID: UInt64 = 0
		plist_get_uint_val(value, &chipID)
		guard chipID != 0 else { throw RustEngineError(message: "device reported an empty UniqueChipID") }
		return chipID
	}

	// MARK: - Download

	/// True when all of `variant`'s files are cached on disk and non-empty.
	private static func isDownloaded(_ variant: Variant) -> Bool {
		variant.files.allSatisfy { isDownloaded($0, in: variant.directory) }
	}

	private static func isDownloaded(_ name: String, in directory: URL) -> Bool {
		let path = directory.appendingPathComponent(name).path
		let attributes = try? FileManager.default.attributesOfItem(atPath: path)
		return (attributes?[.size] as? Int ?? 0) > 0
	}

	/// Fetches whichever of `variant`'s files are missing from the cache.
	/// Progress is over all of the variant's files, cached ones included.
	private static func downloadMissing(
		_ variant: Variant,
		onProgress: @escaping @Sendable (JITProgressStep) -> Void
	) throws {
		let directory = variant.directory
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		let files = variant.files
		let missing = files.enumerated().filter { !isDownloaded($0.element, in: directory) }
		for (offset, item) in missing.enumerated() {
			let number = item.offset + 1
			let completed = files.count - missing.count + offset
			let report: @Sendable (Double) -> Void = { fraction in
				let overall = (Double(completed) + fraction) / Double(files.count)
				onProgress(.downloadingDeveloperDiskImage(file: number, fileCount: files.count, progress: overall))
			}
			report(0)
			let temporary = try download(item.element, variant: variant, onProgress: report)
			let destination = directory.appendingPathComponent(item.element)
			try? FileManager.default.removeItem(at: destination)
			try FileManager.default.moveItem(at: temporary, to: destination)
		}
	}

	/// Where a file of the mirror is fetched from, in order: github.com hands
	/// each file on to raw.githubusercontent.com, then jsDelivr's CDN serves
	/// the same repository when GitHub doesn't answer.
	private static func sources(of name: String, in variant: Variant) -> [URL] {
		let path = "PersonalizedImages/\(variant.folder)/\(name)"
		return [
			"https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/\(path)",
			"https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/\(path)",
			"https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)",
		].compactMap(URL.init(string:))
	}

	/// Downloads `name` from the first source that hands it over, checks it,
	/// and returns the validated temporary file.
	private static func download(
		_ name: String,
		variant: Variant,
		onProgress: @escaping @Sendable (Double) -> Void
	) throws -> URL {
		var firstError: Error?
		for url in sources(of: name, in: variant) {
			let host = url.host ?? "?"
			let temporary = FileManager.default.temporaryDirectory
				.appendingPathComponent("\(UUID().uuidString)-\(name)")
			do {
				FileLogger.log("JIT: DDI \(name) from \(host)…", category: "jit")
				try transfer(URLRequest(url: url), to: temporary, onProgress: onProgress)
				try validate(temporary, named: name)
				return temporary
			} catch is CancellationError {
				try? FileManager.default.removeItem(at: temporary)
				throw CancellationError()
			} catch {
				try? FileManager.default.removeItem(at: temporary)
				FileLogger.log("JIT: DDI \(name) from \(host) failed: \(describe(error))", category: "jit")
				if firstError == nil { firstError = error }
			}
		}
		throw firstError ?? RustEngineError(message: "Couldn't download DDI \(name)")
	}

	/// Downloads `request` to `destination` on URLSession's own queue and
	/// waits for it (the JIT session runs on a thread of its own). Reports
	/// the fraction of the file received as it arrives.
	private static func transfer(
		_ request: URLRequest,
		to destination: URL,
		onProgress: @escaping @Sendable (Double) -> Void
	) throws {
		var request = request
		request.timeoutInterval = 120
		let configuration = URLSessionConfiguration.ephemeral
		configuration.timeoutIntervalForRequest = 120
		configuration.timeoutIntervalForResource = 600
		configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
		let done = DispatchSemaphore(value: 0)
		let transfer = _TransferDelegate(destination: destination, done: done, onProgress: onProgress)
		let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
		defer { session.finishTasksAndInvalidate() }

		session.downloadTask(with: request).resume()
		done.wait()
		let result: Result<Void, Error> = transfer.result() ?? .failure(RustEngineError(message: "download ended without a result"))
		try result.get()
	}

	/// Carries a download's progress and result from URLSession's queue back
	/// to the waiting caller.
	private final class _TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
		private let destination: URL
		private let done: DispatchSemaphore
		private let onProgress: @Sendable (Double) -> Void
		private let lock = NSLock()
		private var value: Result<Void, Error>?
		private var reported = -1.0

		init(
			destination: URL,
			done: DispatchSemaphore,
			onProgress: @escaping @Sendable (Double) -> Void
		) {
			self.destination = destination
			self.done = done
			self.onProgress = onProgress
		}

		func urlSession(
			_ session: URLSession,
			downloadTask: URLSessionDownloadTask,
			didWriteData bytesWritten: Int64,
			totalBytesWritten: Int64,
			totalBytesExpectedToWrite: Int64
		) {
			guard totalBytesExpectedToWrite > 0 else { return }
			let fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
			lock.lock()
			let shouldReport = fraction - reported >= 0.005 || fraction >= 1
			if shouldReport { reported = fraction }
			lock.unlock()
			if shouldReport { onProgress(fraction) }
		}

		func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
			guard let http = downloadTask.response as? HTTPURLResponse else {
				set(.failure(RustEngineError(message: "no HTTP response")))
				return
			}
			guard (200..<300).contains(http.statusCode) else {
				set(.failure(RustEngineError(message: "HTTP \(http.statusCode)")))
				return
			}
			do {
				let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
				let received = (attributes[.size] as? Int) ?? 0
				let expected = Int(http.expectedContentLength)
				if received == 0 {
					set(.failure(RustEngineError(message: "empty download")))
				} else if expected > 0, received != expected {
					set(.failure(RustEngineError(message: "incomplete download (\(received)/\(expected) bytes)")))
				} else {
					try? FileManager.default.removeItem(at: destination)
					try FileManager.default.moveItem(at: location, to: destination)
					set(.success(()))
				}
			} catch {
				set(.failure(error))
			}
		}

		func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
			if let error {
				set(.failure(error))
			} else if result() == nil {
				set(.failure(RustEngineError(message: "no downloaded file")))
			}
			done.signal()
		}

		func result() -> Result<Void, Error>? {
			lock.lock()
			defer { lock.unlock() }
			return value
		}

		private func set(_ result: Result<Void, Error>) {
			lock.lock()
			if value == nil { value = result }
			lock.unlock()
		}
	}

	/// Checks a downloaded file before it goes into the cache: the DMG's UDIF
	/// trailer, a parseable BuildManifest and non-empty payload files.
	private static func validate(_ file: URL, named name: String) throws {
		let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
		let size = (attributes[.size] as? Int) ?? 0
		guard size > 0 else { throw RustEngineError(message: "\(name) is empty") }
		switch name {
		case "Image.dmg":
			guard size > 512 else {
				throw RustEngineError(message: "Image.dmg is too small")
			}
			let handle = try FileHandle(forReadingFrom: file)
			defer { try? handle.close() }
			try handle.seek(toOffset: UInt64(size - 512))
			let trailer = try handle.read(upToCount: 4) ?? Data()
			guard trailer == Data("koly".utf8) else {
				throw RustEngineError(message: "Image.dmg has no UDIF trailer")
			}
		case "BuildManifest.plist":
			let data = try Data(contentsOf: file, options: .mappedIfSafe)
			guard let parsed = try? PropertyListSerialization.propertyList(from: data, format: nil),
			      let plist = parsed as? [String: Any],
			      let identities = plist["BuildIdentities"] as? [[String: Any]],
			      !identities.isEmpty else {
				throw RustEngineError(message: "BuildManifest.plist is not a DDI build manifest")
			}
		default:
			break
		}
	}

	// MARK: - Helpers

	private static func check(_ error: UnsafeMutablePointer<IdeviceFfiError>?, _ step: String) throws {
		guard let error else { return }
		let message = error.pointee.message.map { String(cString: $0) } ?? ""
		let code = error.pointee.code
		let subCode = error.pointee.sub_code
		idevice_error_free(error)
		throw IDeviceSwiftError(message: "\(step) failed (\(message) code=\(code) sub=\(subCode))")
	}

	private static func describe(_ error: Error) -> String {
		(error as? LocalizedError)?.errorDescription ?? String(describing: error)
	}
}
