//
//  InstalledAppState.swift
//  PPSign
//
//  Created by Ryuk
//

import Foundation
import UIKit
import Combine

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

	/// The installed app's icon, from the same system registry.
	private static var _iconCache: [String: UIImage] = [:]

	static func icon(for bundleID: String) -> UIImage? {
		if let cached = _iconCache[bundleID] {
			return cached
		}
		if let icon = _iconUncached(for: bundleID) {
			_iconCache[bundleID] = icon
			return icon
		}
		// A source bundle ID may be installed with a team suffix
		// (bundleID.teamID); resolve the on-device copy too and cache the
		// icon under both IDs.
		guard let installed = installedSourceApp(bundleID),
		      installed.bundleID != bundleID else { return nil }
		if let icon = _iconCache[installed.bundleID] ?? _iconUncached(for: installed.bundleID) {
			_iconCache[installed.bundleID] = icon
			_iconCache[bundleID] = icon
			return icon
		}
		return nil
	}

	private static func _iconUncached(for bundleID: String) -> UIImage? {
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
			if let data = fn(proxy, iconSelector, variant, UIScreen.main.scale)?.takeUnretainedValue() as Data?,
			   !data.isEmpty, let image = UIImage(data: data) {
				return image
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
