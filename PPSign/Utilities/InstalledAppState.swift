//
//  InstalledAppState.swift
//  PPSign
//
//  Created by Ryuk
//

import Foundation
import UIKit
import Combine
import CryptoKit
import ImageIO

struct InstalledAppState: Equatable, CustomStringConvertible {
	let version: String?
	let build: String?
	let teamID: String?
	let bundlePath: String?

	var description: String {
		"version=\(version ?? "?") build=\(build ?? "?") team=\(teamID ?? "?") bundle=\(bundlePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? "?")"
	}

	static func current(for bundleID: String) -> InstalledAppState? {
		guard
			let className = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvblByb3h5")!, encoding: .utf8), // LSApplicationProxy
			let selectorName = String(data: Data(base64Encoded: "YXBwbGljYXRpb25Qcm94eUZvcklkZW50aWZpZXI6")!, encoding: .utf8), // applicationProxyForIdentifier:
			let proxyClass = NSClassFromString(className) as? NSObject.Type,
			proxyClass.responds(to: NSSelectorFromString(selectorName)),
			let proxy = proxyClass.perform(NSSelectorFromString(selectorName), with: bundleID)?.takeUnretainedValue() as? NSObject
		else { return nil }

		if let appState = proxy.read("appState") as? NSObject,
		   appState.read("isPlaceholder") as? Bool == true { return nil }

		let state = InstalledAppState(
			version: proxy.read("shortVersionString") as? String,
			build: proxy.read("bundleVersion") as? String,
			teamID: proxy.read("teamID") as? String,
			bundlePath: (proxy.read("bundleURL") as? URL)?.path
		)
		return state.version == nil && state.bundlePath == nil ? nil : state
	}
}

extension InstalledAppState {
	/// A bundle ID lookup table built from one `allBundleIDs()` snapshot, so a
	/// refresh over many source apps doesn't re-query the device registry for
	/// every row.
	struct InstalledBundleIndex {
		private let _matches: [String: [String]]

		init(bundleIDs: [String]) {
			var matches: [String: [String]] = [:]
			for id in bundleIDs {
				matches[id, default: []].append(id)
				var cursor = id
				while let dot = cursor.lastIndex(of: ".") {
					cursor = String(cursor[..<dot])
					matches[cursor, default: []].append(id)
				}
			}
			self._matches = matches.mapValues { Array(Set($0)).sorted { $0.count < $1.count } }
		}

		func candidates(for sourceID: String) -> [String] {
			_matches[sourceID] ?? []
		}
	}

	private static let _bundleIDsLock = NSLock()
	private static var _bundleIDsCache: (ids: [String], date: Date)?
	private static let _bundleIDsTTL: TimeInterval = 5

	/// One `allBundleIDs()` snapshot for callers refreshing a list of apps.
	static func bundleIndex() -> InstalledBundleIndex {
		InstalledBundleIndex(bundleIDs: allBundleIDs())
	}

	/// The installed copy of a source app, by bundle ID as signed here:
	/// the source ID itself (certificate signing) or with the team suffix
	/// (Apple ID signing). Device registry only, no local-record guessing.
	static func installedSourceApp(
		_ sourceID: String,
		index: InstalledBundleIndex? = nil
	) -> (bundleID: String, state: InstalledAppState)? {
		// Exact ID (certificate signing) or any team suffix (Apple ID
		// signing, whoever's team it was).
		var candidates = (index ?? bundleIndex()).candidates(for: sourceID)
		if candidates.isEmpty {
			// allApplications needs an entitlement we don't have; probe
			// the exact ID and saved teams' suffixes directly.
			candidates = [sourceID] + AppleAccountStore.accounts.compactMap(\.teamID).map { sourceID + "." + $0 }
		}
		for candidate in candidates.sorted(by: { $0.count < $1.count }) {
			if let state = current(for: candidate) {
				return (candidate, state)
			}
		}
		return nil
	}

	/// Every installed bundle ID, from the system registry. Cached for a few
	/// seconds so a refresh loop calls into the registry only once.
	static func allBundleIDs() -> [String] {
		_bundleIDsLock.lock()
		if let cached = _bundleIDsCache, Date().timeIntervalSince(cached.date) < _bundleIDsTTL {
			_bundleIDsLock.unlock()
			return cached.ids
		}
		_bundleIDsLock.unlock()

		let ids = _queryBundleIDs()
		_bundleIDsLock.lock()
		_bundleIDsCache = (ids, Date())
		_bundleIDsLock.unlock()
		return ids
	}

	private static func _queryBundleIDs() -> [String] {
		guard let className = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvbldvcmtzcGFjZQ==")!, encoding: .utf8),
		      let workspaceClass = NSClassFromString(className) as? NSObject.Type,
		      let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
		      let apps = workspace.perform(NSSelectorFromString("allApplications"))?.takeUnretainedValue() as? [NSObject]
		else { return [] }
		return apps.compactMap { $0.read("applicationIdentifier") as? String }
	}

	@MainActor private static var _sourceIconCache: [String: UIImage] = [:]

	/// Source icon already loaded this session, if any.
	@MainActor
	static func cachedSourceIcon(for bundleID: String) -> UIImage? {
		_sourceIconCache[bundleID]
	}

	@MainActor
	static func storeSourceIcon(_ image: UIImage, for bundleID: String) {
		_sourceIconCache[bundleID] = image
	}

	/// The installed app's bundle on disk, so its icon can be rendered through
	/// the same IconServices path (dynamic/tinted aware) as library icons.
	static func installedBundleURL(for bundleID: String) -> URL? {
		guard
			let className = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvblByb3h5")!, encoding: .utf8),
			let selectorName = String(data: Data(base64Encoded: "YXBwbGljYXRpb25Qcm94eUZvcklkZW50aWZpZXI6")!, encoding: .utf8),
			let proxyClass = NSClassFromString(className) as? NSObject.Type,
			proxyClass.responds(to: NSSelectorFromString(selectorName)),
			let proxy = proxyClass.perform(NSSelectorFromString(selectorName), with: bundleID)?.takeUnretainedValue() as? NSObject
		else { return nil }
		return proxy.read("bundleURL") as? URL
	}

	/// Opens an installed app by bundle ID.
	static func open(bundleID: String) {
		guard let className = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvbldvcmtzcGFjZQ==")!, encoding: .utf8),
		      let workspaceClass = NSClassFromString(className) as? NSObject.Type,
		      let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject
		else { return }
		_ = workspace.perform(NSSelectorFromString("openApplicationWithBundleID:"), with: bundleID)
	}

	// MARK: - Installed icon cache (memory + disk)

	/// Per-row icon updates for `FRAppIconView`. A non-nil image is a resolved
	/// icon; nil means the registry probe finished with no icon available and
	/// the row should fall back to its local bundle/source icon. Always sent on
	/// the main thread so subscribers can mutate SwiftUI `@State` safely.
	static let iconUpdates = PassthroughSubject<(bundleID: String, image: UIImage?), Never>()

	private static let _iconLock = NSLock()
	private static var _iconCache: [String: UIImage] = [:]
	/// Recent lookups that found no icon, so every SwiftUI redraw does not
	/// re-run the expensive registry probe for an app that is not installed.
	private static var _iconMissCache: [String: Date] = [:]
	private static let _iconMissTTL: TimeInterval = 60

	/// Emits an icon update for one bundle ID. Callers must release `_iconLock`
	/// before calling this; hops to the main thread when needed.
	private static func _emitIconUpdate(bundleID: String, image: UIImage?) {
		if Thread.isMainThread {
			iconUpdates.send((bundleID: bundleID, image: image))
		} else {
			DispatchQueue.main.async {
				iconUpdates.send((bundleID: bundleID, image: image))
			}
		}
	}

	private static let _iconScaleLock = NSLock()
	private static var _cachedScreenScale: CGFloat?

	/// Serial queue for off-main writes to the on-disk icon cache.
	private static let _iconDiskQueue = DispatchQueue(label: "com.linkpass.ppsign.installedicons", qos: .utility)

	/// `Caches/InstalledIcons/` — icon data persisted across launches so a
	/// cold start does not have to re-query `LSApplicationProxy` for every
	/// installed app.
	private static var _iconDiskDirectory: URL? {
		guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
		return caches.appendingPathComponent("InstalledIcons", isDirectory: true)
	}

	private static func _iconDiskURL(for bundleID: String) -> URL? {
		guard let directory = _iconDiskDirectory else { return nil }
		let hash = SHA256.hash(data: Data(bundleID.utf8)).map { String(format: "%02x", $0) }.joined()
		return directory.appendingPathComponent(hash).appendingPathExtension("png")
	}

	/// O(1) memory-only lookup. Never touches the disk, `LSApplicationProxy`
	/// or `allBundleIDs()`, so SwiftUI `body` can call it on every redraw.
	static func cachedIcon(for bundleID: String) -> UIImage? {
		_iconLock.lock()
		defer { _iconLock.unlock() }
		return _iconCache[bundleID]
	}

	/// Memory → disk, synchronously. The disk PNG is small and memory-mapped,
	/// and a hit populates the memory cache, so SwiftUI `body` can call this
	/// on every redraw and still show the icon in the first frame instead of
	/// flashing the placeholder while an async task resolves it. Only the
	/// LSApplicationProxy registry probe stays async (see `icon(for:)`).
	static func cachedOrDiskIcon(for bundleID: String) -> UIImage? {
		if let cached = cachedIcon(for: bundleID) { return cached }
		guard let diskIcon = _iconFromDisk(for: bundleID) else { return nil }
		_iconLock.lock()
		_iconCache[bundleID] = diskIcon
		_iconMissCache.removeValue(forKey: bundleID)
		_iconLock.unlock()
		_emitIconUpdate(bundleID: bundleID, image: diskIcon)
		return diskIcon
	}

	/// Loads icons for a whole list off the main thread, a few at a time,
	/// so rows hit the memory cache instead of each probing the registry
	/// when it first appears.
	/// Launch/library-entry prewarm: disk cache only, off the main thread.
	/// Icons are downsampled and display-prepared on read, so rows show
	/// them in the first frame with no registry probe and no placeholder.
	static func prewarmIcons(bundleIDs: [String], scale: CGFloat? = nil) {
		let ids = Array(Set(bundleIDs)).filter { cachedIcon(for: $0) == nil }
		guard !ids.isEmpty else { return }
		DispatchQueue.global(qos: .userInitiated).async {
			for id in ids { _ = cachedOrDiskIcon(for: id) }
		}
	}

	/// Entry point for `FRAppIconView` on a memory/disk miss: a memory hit
	/// publishes immediately, a fresh negative cache publishes nil, otherwise
	/// the bundle ID joins the main-thread chunked registry probe queue
	/// (deduplicated through `_prewarmQueued`).
	static func requestRegistryIcon(for bundleID: String, version: String? = nil, scale: CGFloat? = nil) {
		if let cached = cachedIcon(for: bundleID) {
			_emitIconUpdate(bundleID: bundleID, image: cached)
			return
		}
		_iconLock.lock()
		let missedAt = _iconMissCache[bundleID]
		_iconLock.unlock()
		if let missedAt, Date().timeIntervalSince(missedAt) < _iconMissTTL {
			_emitIconUpdate(bundleID: bundleID, image: nil)
			return
		}
		_enqueueValidation([(bundleID: bundleID, version: version)], scale: scale)
	}

	/// Silent validation after cached icons are on screen: only apps whose
	/// version changed (or that have no cached icon) go through the
	/// registry, two per runloop hop on the main thread where the probe
	/// is fast. Unchanged apps never touch the registry again.
	static func validateIcons(apps: [(bundleID: String, version: String?)], scale: CGFloat? = nil) {
		// Stale check (disk reads) off the main thread; only new bundle
		// IDs and version changes ever reach the registry step below.
		DispatchQueue.global(qos: .utility).async {
			let versions = _iconVersions()
			let stale = apps.filter { app in
				if cachedOrDiskIcon(for: app.bundleID) == nil { return true }
				guard let version = app.version else { return false }
				return versions[app.bundleID] != version
			}
			guard !stale.isEmpty else { return }
			_enqueueValidation(stale, scale: scale)
		}
	}

	private static func _enqueueValidation(_ stale: [(bundleID: String, version: String?)], scale: CGFloat?) {
		_prewarmQueueLock.lock()
		for app in stale where !_prewarmQueued.contains(app.bundleID) {
			_prewarmQueued.insert(app.bundleID)
			_prewarmQueue.append((app.bundleID, app.version))
		}
		let shouldStart = !_prewarmRunning
		if shouldStart { _prewarmRunning = true }
		_prewarmQueueLock.unlock()
		guard shouldStart else { return }
		DispatchQueue.main.async { _validateStep(scale: scale) }
	}

	private static var _prewarmQueue: [(String, String?)] = []
	private static var _prewarmQueued: Set<String> = []
	private static var _prewarmRunning = false
	private static let _prewarmQueueLock = NSLock()
	private static let _iconVersionsKey = "PPSign.iconVersions"

	private static func _iconVersions() -> [String: String] {
		UserDefaults.standard.dictionary(forKey: _iconVersionsKey) as? [String: String] ?? [:]
	}

	private static func _validateStep(scale: CGFloat?) {
		_prewarmQueueLock.lock()
		let batch = Array(_prewarmQueue.prefix(2))
		_prewarmQueue.removeFirst(batch.count)
		for (id, _) in batch { _prewarmQueued.remove(id) }
		let more = !_prewarmQueue.isEmpty
		if !more { _prewarmRunning = false }
		_prewarmQueueLock.unlock()
		var versions = _iconVersions()
		for (id, version) in batch {
			// Fetch a fresh registry icon first; the existing memory/disk
			// cache is only replaced once the new one succeeds, so a failed
			// probe or a killed process never loses the old icon.
			if _fetchFreshIcon(for: id, scale: scale) != nil {
				if let version { versions[id] = version }
			} else if cachedIcon(for: id) == nil && _iconFromDisk(for: id) == nil {
				// Confirmed miss: neither memory nor disk has an icon, so
				// record it and let the row stop waiting and fall back.
				_iconLock.lock()
				_iconMissCache[id] = Date()
				_iconLock.unlock()
				_emitIconUpdate(bundleID: id, image: nil)
			}
		}
		UserDefaults.standard.set(versions, forKey: _iconVersionsKey)
		if more {
			DispatchQueue.main.async { _validateStep(scale: scale) }
		}
	}

	/// Registry probe that bypasses the memory/disk caches and overwrites
	/// both only when a valid icon is returned.
	private static func _fetchFreshIcon(for bundleID: String, scale: CGFloat?) -> UIImage? {
		let resolvedScale = _resolvedScale(scale)
		guard let data = _iconDataUncached(for: bundleID, scale: resolvedScale),
		      let icon = _storeIcon(data: data, for: bundleID) else { return nil }
		return icon
	}

	/// Screen scale captured once on the main thread, so background icon
	/// lookups never access `UIScreen.main` off the main actor.
	@MainActor
	static func currentScreenScale() -> CGFloat {
		let scale = UIScreen.main.scale
		_iconScaleLock.lock()
		_cachedScreenScale = scale
		_iconScaleLock.unlock()
		return scale
	}

	private static func _resolvedScale(_ explicit: CGFloat?) -> CGFloat {
		if let explicit, explicit > 0 {
			_iconScaleLock.lock()
			_cachedScreenScale = explicit
			_iconScaleLock.unlock()
			return explicit
		}
		_iconScaleLock.lock()
		let cached = _cachedScreenScale
		_iconScaleLock.unlock()
		if let cached, cached > 0 { return cached }
		if Thread.isMainThread {
			let scale = UIScreen.main.scale
			_iconScaleLock.lock()
			_cachedScreenScale = scale
			_iconScaleLock.unlock()
			return scale
		}
		// Safe fallback for background lookups before the main thread ever
		// captured the scale (all modern iPhones are 3x).
		return 3
	}

	/// The installed app's icon: memory cache → on-disk cache → system
	/// registry (`LSApplicationProxy`). Safe to call off the main thread; pass
	/// `scale` captured on the main actor to avoid reading `UIScreen.main` here.
	static func icon(for bundleID: String, scale: CGFloat? = nil) -> UIImage? {
		_iconLock.lock()
		if let cached = _iconCache[bundleID] {
			_iconLock.unlock()
			return cached
		}
		if let missedAt = _iconMissCache[bundleID], Date().timeIntervalSince(missedAt) < _iconMissTTL {
			_iconLock.unlock()
			return nil
		}
		_iconLock.unlock()

		// Disk cache next: skips the LSApplicationProxy IPC entirely on a
		// warm-install cold launch.
		if let diskIcon = _iconFromDisk(for: bundleID) {
			_iconLock.lock()
			_iconCache[bundleID] = diskIcon
			_iconMissCache.removeValue(forKey: bundleID)
			_iconLock.unlock()
			_emitIconUpdate(bundleID: bundleID, image: diskIcon)
			return diskIcon
		}

		let resolvedScale = _resolvedScale(scale)

		if let data = _iconDataUncached(for: bundleID, scale: resolvedScale),
		   let icon = _storeIcon(data: data, for: bundleID) {
			return icon
		}

		// A source bundle ID may be installed with a team suffix
		// (bundleID.teamID); resolve the on-device copy too and cache the
		// icon under both IDs.
		if let installed = installedSourceApp(bundleID), installed.bundleID != bundleID {
			_iconLock.lock()
			let installedCached = _iconCache[installed.bundleID]
			_iconLock.unlock()
			if let cached = installedCached {
				_iconLock.lock()
				_iconCache[bundleID] = cached
				_iconMissCache.removeValue(forKey: bundleID)
				_iconLock.unlock()
				_emitIconUpdate(bundleID: bundleID, image: cached)
				return cached
			}
			if let diskIcon = _iconFromDisk(for: installed.bundleID) {
				if let url = _iconDiskURL(for: installed.bundleID),
				   let data = try? Data(contentsOf: url) {
					_writeIconToDisk(data, for: bundleID)
				}
				_iconLock.lock()
				_iconCache[installed.bundleID] = diskIcon
				_iconCache[bundleID] = diskIcon
				_iconMissCache.removeValue(forKey: bundleID)
				_iconMissCache.removeValue(forKey: installed.bundleID)
				_iconLock.unlock()
				_emitIconUpdate(bundleID: bundleID, image: diskIcon)
				_emitIconUpdate(bundleID: installed.bundleID, image: diskIcon)
				return diskIcon
			}
			if let data = _iconDataUncached(for: installed.bundleID, scale: resolvedScale),
			   let icon = _storeIcon(data: data, for: installed.bundleID) {
				// Also persist under the requested (unsuffixed) ID so the
				// synchronous first-frame disk read hits next launch.
				_writeIconToDisk(data, for: bundleID)
				_iconLock.lock()
				_iconCache[bundleID] = icon
				_iconMissCache.removeValue(forKey: bundleID)
				_iconLock.unlock()
				_emitIconUpdate(bundleID: bundleID, image: icon)
				return icon
			}
		}

		_iconLock.lock()
		_iconMissCache[bundleID] = Date()
		_iconLock.unlock()
		return nil
	}

	/// Stores a freshly fetched icon: the memory cache gets the downsampled
	/// display-ready image, while the original PNG data is written atomically
	/// to disk. Re-encoding a `preparingForDisplay()` image with `pngData()`
	/// can fail on iOS and lose the disk copy, so the raw bytes are persisted
	/// as-is and downsampled again when read back.
	@discardableResult
	private static func _storeIcon(data: Data, for bundleID: String) -> UIImage? {
		guard let image = UIImage(data: data) else { return nil }
		let displayImage = _downsampled(image)
		_iconLock.lock()
		_iconCache[bundleID] = displayImage
		_iconMissCache.removeValue(forKey: bundleID)
		_iconLock.unlock()
		_emitIconUpdate(bundleID: bundleID, image: displayImage)
		_writeIconToDisk(data, for: bundleID)
		return displayImage
	}

	/// Icons render at 57pt; keep at most 180px so decode and memory stay
	/// cheap however large the registry image is.
	private static func _downsampled(_ image: UIImage) -> UIImage {
		let maxSide: CGFloat = 180
		let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
		guard max(pixels.width, pixels.height) > maxSide else {
			return image.preparingForDisplay() ?? image
		}
		let ratio = maxSide / max(pixels.width, pixels.height)
		let target = CGSize(width: pixels.width * ratio, height: pixels.height * ratio)
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
			image.draw(in: CGRect(origin: .zero, size: target))
		}
		return resized.preparingForDisplay() ?? resized
	}

	private static func _iconFromDisk(for bundleID: String) -> UIImage? {
		guard let url = _iconDiskURL(for: bundleID),
		      let source = CGImageSourceCreateWithURL(url as CFURL, nil),
		      let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
			      kCGImageSourceCreateThumbnailFromImageAlways: true,
			      kCGImageSourceThumbnailMaxPixelSize: 180,
			      kCGImageSourceCreateThumbnailWithTransform: true,
		      ] as CFDictionary)
		else { return nil }
		let image = UIImage(cgImage: cgImage)
		return image.preparingForDisplay() ?? image
	}

	private static func _writeIconToDisk(_ data: Data, for bundleID: String) {
		guard !data.isEmpty, let directory = _iconDiskDirectory, let url = _iconDiskURL(for: bundleID) else { return }
		_iconDiskQueue.async {
			let fm = FileManager.default
			if !fm.fileExists(atPath: directory.path) {
				try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
			}
			try? data.write(to: url, options: .atomic)
		}
	}

	private static func _iconDataUncached(for bundleID: String, scale: CGFloat) -> Data? {
		guard
			let className = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvblByb3h5")!, encoding: .utf8),
			let selectorName = String(data: Data(base64Encoded: "YXBwbGljYXRpb25Qcm94eUZvcklkZW50aWZpZXI6")!, encoding: .utf8),
			let proxyClass = NSClassFromString(className) as? NSObject.Type,
			proxyClass.responds(to: NSSelectorFromString(selectorName)),
			let proxy = proxyClass.perform(NSSelectorFromString(selectorName), with: bundleID)?.takeUnretainedValue() as? NSObject
		else { return nil }
		// iconDataForVariant:scale: — variant 2 is the home-screen icon.
		let iconSelector = NSSelectorFromString("iconDataForVariant:scale:")
		guard proxy.responds(to: iconSelector),
		      let method = class_getInstanceMethod(type(of: proxy), iconSelector) else { return nil }
		typealias IconFn = @convention(c) (NSObject, Selector, Int, CGFloat) -> Unmanaged<NSData>?
		let fn = unsafeBitCast(method_getImplementation(method), to: IconFn.self)
		for variant in [2, 1, 0] {
			if let data = fn(proxy, iconSelector, variant, scale)?.takeUnretainedValue() as Data?,
			   !data.isEmpty {
				return data
			}
		}
		return nil
	}
}

/// Loads a source's icon for one row and publishes it only to that row.
@MainActor
final class SourceIconLoader: ObservableObject {
	@Published private(set) var image: UIImage?
	private var _task: Task<Void, Never>?
	private var _loadedBundleID: String?

	func load(bundleID: String, url: URL) {
		if _loadedBundleID == bundleID, image != nil { return }
		_loadedBundleID = bundleID
		if let cached = InstalledAppState.cachedSourceIcon(for: bundleID) {
			image = cached
			return
		}
		image = nil
		_task?.cancel()
		_task = Task { [weak self] in
			let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
				guard let data = try? Data(contentsOf: url) else { return nil }
				return UIImage(data: data)
			}.value
			guard !Task.isCancelled, let loaded else { return }
			InstalledAppState.storeSourceIcon(loaded, for: bundleID)
			self?.image = loaded
		}
	}

	func cancel() {
		_task?.cancel()
	}
}

private extension NSObject {
	func read(_ key: String) -> Any? {
		responds(to: NSSelectorFromString(key)) ? value(forKey: key) : nil
	}
}
