//
//  InstalledAppState.swift
//  PPSign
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

	/// UserDefaults key for the cached sideloaded-app enumeration.
	static let deviceAppsKey = "PPSign.cachedDeviceApps"
	/// Posted after `cachedDeviceApps` is written.
	static let deviceAppsDidChange = Notification.Name("PPSign.cachedDeviceAppsChanged")

	// Base64 keeps the private selector names out of plain strings in the binary.
	private static let _proxyClassName = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvblByb3h5")!, encoding: .utf8)!
	private static let _proxyForIDSelector = String(data: Data(base64Encoded: "YXBwbGljYXRpb25Qcm94eUZvcklkZW50aWZpZXI6")!, encoding: .utf8)!
	private static let _workspaceClassName = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvbldvcmtzcGFjZQ==")!, encoding: .utf8)!
	private static let _defaultWorkspaceSelector = "defaultWorkspace"
	private static let _allApplicationsSelector = "allApplications"
	private static let _openApplicationSelector = "openApplicationWithBundleID:"

	var description: String {
		"version=\(version ?? "?") build=\(build ?? "?") team=\(teamID ?? "?") bundle=\(bundlePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } ?? "?")"
	}

	static func current(for bundleID: String) -> InstalledAppState? {
		let selector = NSSelectorFromString(_proxyForIDSelector)
		guard
			let proxyClass = NSClassFromString(_proxyClassName) as? NSObject.Type,
			proxyClass.responds(to: selector),
			let proxy = proxyClass.perform(selector, with: bundleID)?.takeUnretainedValue() as? NSObject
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
	private static let _deviceAppsLock = NSLock()
	private static var _deviceAppsCache: [RustEngine.SideloadedApp]?
	private static var _deviceIndexCache: InstalledDeviceIndex?

	/// The cached enumeration of sideloaded apps on the device, shared by every
	/// reader instead of each decoding the JSON itself. Writing it posts
	/// `deviceAppsDidChange`.
	static var cachedDeviceApps: [RustEngine.SideloadedApp] {
		get {
			_deviceAppsLock.lock()
			if let cached = _deviceAppsCache {
				_deviceAppsLock.unlock()
				return cached
			}
			_deviceAppsLock.unlock()

			let apps: [RustEngine.SideloadedApp]
			if let data = UserDefaults.standard.data(forKey: deviceAppsKey),
			   let decoded = try? JSONDecoder().decode([RustEngine.SideloadedApp].self, from: data) {
				apps = decoded
			} else {
				apps = []
			}
			_deviceAppsLock.lock()
			_deviceAppsCache = apps
			_deviceIndexCache = nil
			_deviceAppsLock.unlock()
			return apps
		}
		set {
			UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: deviceAppsKey)
			_deviceAppsLock.lock()
			_deviceAppsCache = newValue
			_deviceIndexCache = nil
			_deviceAppsLock.unlock()
			NotificationCenter.default.post(name: deviceAppsDidChange, object: nil)
		}
	}

	/// Bundle ID index over `cachedDeviceApps`, rebuilt only after a write.
	static func deviceIndex() -> InstalledDeviceIndex {
		_deviceAppsLock.lock()
		if let cached = _deviceIndexCache {
			_deviceAppsLock.unlock()
			return cached
		}
		_deviceAppsLock.unlock()

		let index = InstalledDeviceIndex(apps: cachedDeviceApps)
		_deviceAppsLock.lock()
		if _deviceIndexCache == nil { _deviceIndexCache = index }
		let result = _deviceIndexCache ?? index
		_deviceAppsLock.unlock()
		return result
	}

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

	/// A lookup table from source app ID to the sideloaded device app whose
	/// bundle ID is the ID itself or carries a team suffix (`id.<TeamID>`).
	struct InstalledDeviceIndex {
		private let _byKey: [String: RustEngine.SideloadedApp]

		init(apps: [RustEngine.SideloadedApp]) {
			var map: [String: RustEngine.SideloadedApp] = [:]
			for app in apps {
				map[app.bundleID] = app
				var cursor = app.bundleID
				while let dot = cursor.lastIndex(of: ".") {
					cursor = String(cursor[..<dot])
					if map[cursor] == nil { map[cursor] = app }
				}
			}
			self._byKey = map
		}

		func app(for sourceID: String) -> RustEngine.SideloadedApp? {
			_byKey[sourceID]
		}
	}

	/// The installed copy of a source app, by bundle ID as signed here:
	/// the source ID itself (certificate signing) or with the team suffix
	/// (Apple ID signing). Device registry only, no local-record guessing.
	static func installedSourceApp(
		_ sourceID: String,
		index: InstalledBundleIndex? = nil,
		teamIDs: [String]? = nil
	) -> (bundleID: String, state: InstalledAppState)? {
		// Exact ID (certificate signing) or any team suffix (Apple ID
		// signing, whoever's team it was).
		var candidates = (index ?? bundleIndex()).candidates(for: sourceID)
		if candidates.isEmpty {
			// allApplications needs an entitlement we don't have; probe
			// the exact ID and saved teams' suffixes directly.
			let teams = teamIDs ?? AppleAccountStore.accounts.compactMap(\.teamID)
			candidates = [sourceID] + teams.map { sourceID + "." + $0 }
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
		guard let workspaceClass = NSClassFromString(_workspaceClassName) as? NSObject.Type,
		      let workspace = workspaceClass.perform(NSSelectorFromString(_defaultWorkspaceSelector))?.takeUnretainedValue() as? NSObject,
		      let apps = workspace.perform(NSSelectorFromString(_allApplicationsSelector))?.takeUnretainedValue() as? [NSObject]
		else { return [] }
		return apps.compactMap { $0.read("applicationIdentifier") as? String }
	}

	/// Opens an installed app by bundle ID.
	static func open(bundleID: String) {
		guard let workspaceClass = NSClassFromString(_workspaceClassName) as? NSObject.Type,
		      let workspace = workspaceClass.perform(NSSelectorFromString(_defaultWorkspaceSelector))?.takeUnretainedValue() as? NSObject
		else { return }
		_ = workspace.perform(NSSelectorFromString(_openApplicationSelector), with: bundleID)
	}

	/// Reads the installed app's raw icon PNG data from the system registry
	/// (`LSApplicationProxy`). Used only as the Nuke cache-miss fallback for
	/// sideloaded apps; the result is stored through `ImagePipeline.shared.cache`
	/// by the caller. Safe to call off the main thread.
	static func iconDataUncached(for bundleID: String, scale: CGFloat) -> Data? {
		let selector = NSSelectorFromString(InstalledAppState._proxyForIDSelector)
		guard
			let proxyClass = NSClassFromString(InstalledAppState._proxyClassName) as? NSObject.Type,
			proxyClass.responds(to: selector),
			let proxy = proxyClass.perform(selector, with: bundleID)?.takeUnretainedValue() as? NSObject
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

/// True when `bundleID` is `id` itself or carries a team suffix
/// (`id.<TeamID>`), which is how Apple ID signing installs an app.
func bundleIDMatches(_ bundleID: String, _ id: String) -> Bool {
	bundleID == id || bundleID.hasPrefix(id + ".")
}

private extension NSObject {
	func read(_ key: String) -> Any? {
		responds(to: NSSelectorFromString(key)) ? value(forKey: key) : nil
	}
}
