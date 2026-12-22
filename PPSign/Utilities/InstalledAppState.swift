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

	private static let _iconLock = NSLock()
	private static var _iconCache: [String: UIImage] = [:]
	/// Recent lookups that found no icon, so every SwiftUI redraw does not
	/// re-run the expensive registry probe for an app that is not installed.
	private static var _iconMissCache: [String: Date] = [:]
	private static let _iconMissTTL: TimeInterval = 60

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
		return diskIcon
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
			return diskIcon
		}

		let resolvedScale = _resolvedScale(scale)

		if let data = _iconDataUncached(for: bundleID, scale: resolvedScale),
		   let icon = UIImage(data: data) {
			_storeIcon(icon, data: data, for: bundleID)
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
				return cached
			}
			if let diskIcon = _iconFromDisk(for: installed.bundleID) {
				if let data = diskIcon.pngData() { _writeIconToDisk(data, for: bundleID) }
				_iconLock.lock()
				_iconCache[installed.bundleID] = diskIcon
				_iconCache[bundleID] = diskIcon
				_iconMissCache.removeValue(forKey: bundleID)
				_iconMissCache.removeValue(forKey: installed.bundleID)
				_iconLock.unlock()
				return diskIcon
			}
			if let data = _iconDataUncached(for: installed.bundleID, scale: resolvedScale),
			   let icon = UIImage(data: data) {
				_storeIcon(icon, data: data, for: installed.bundleID)
				// Also persist under the requested (unsuffixed) ID so the
				// synchronous first-frame disk read hits next launch.
				_writeIconToDisk(data, for: bundleID)
				_iconLock.lock()
				_iconCache[bundleID] = icon
				_iconMissCache.removeValue(forKey: bundleID)
				_iconLock.unlock()
				return icon
			}
		}

		_iconLock.lock()
		_iconMissCache[bundleID] = Date()
		_iconLock.unlock()
		return nil
	}

	private static func _storeIcon(_ image: UIImage, data: Data, for bundleID: String) {
		_iconLock.lock()
		_iconCache[bundleID] = image
		_iconMissCache.removeValue(forKey: bundleID)
		_iconLock.unlock()
		_writeIconToDisk(data, for: bundleID)
	}

	private static func _iconFromDisk(for bundleID: String) -> UIImage? {
		guard let url = _iconDiskURL(for: bundleID),
		      FileManager.default.fileExists(atPath: url.path),
		      let data = try? Data(contentsOf: url, options: .mappedIfSafe),
		      !data.isEmpty,
		      let image = UIImage(data: data)
		else { return nil }
		return image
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
