//
//  InstalledAppState.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation
import UIKit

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

	private static var _sourceIconCache: [String: UIImage] = [:]
	private static var _sourceIconLoading: Set<String> = []

	/// Source icon, downloaded once and kept for the session.
	static func sourceIcon(for bundleID: String, url: URL) -> UIImage? {
		if let cached = _sourceIconCache[bundleID] { return cached }
		guard _sourceIconLoading.insert(bundleID).inserted else { return nil }
		Task.detached(priority: .utility) {
			if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
				await MainActor.run { _sourceIconCache[bundleID] = image; NotificationCenter.default.post(name: .init("PPSign.sourceIconLoaded"), object: nil) }
			}
		}
		return nil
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
		guard let icon = _iconUncached(for: bundleID) else { return nil }
		_iconCache[bundleID] = icon
		return icon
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

private extension NSObject {
	func read(_ key: String) -> Any? {
		responds(to: NSSelectorFromString(key)) ? value(forKey: key) : nil
	}
}
