//
//  FRAppIconView.swift
//  PPSign
//
//  Created by samara on 18.04.2025.
//

import SwiftUI
import Combine

@MainActor
final class FRIconCache {
	static let shared = FRIconCache()
	private init() {}

	private let cache = NSCache<NSString, UIImage>()

	/// NSCache purges under memory pressure (which a large install triggers), blanking
	/// the icon mid-render. This bounded LRU keeps recent icons resident so they never flash.
	private var _pinned: [NSString: UIImage] = [:]
	private var _pinnedOrder: [NSString] = []
	private let _pinnedLimit = 24

	func image(for url: URL) -> UIImage? {
		cachedImage(forKey: url.path as NSString)
	}

	private func cachedImage(forKey k: NSString) -> UIImage? {
		if let img = cache.object(forKey: k) { return img }
		if let img = _pinned[k] {
			cache.setObject(img, forKey: k) // repopulate tier 1 after a purge
			// Bump recency so a frequently-shown icon isn't evicted as "oldest".
			if let idx = _pinnedOrder.firstIndex(of: k) {
				_pinnedOrder.remove(at: idx)
				_pinnedOrder.append(k)
			}
			return img
		}
		return nil
	}

	func insert(_ image: UIImage, for url: URL) {
		store(image, forKey: url.path as NSString)
	}

	private func store(_ image: UIImage, forKey k: NSString) {
		cache.setObject(image, forKey: k)

		if let idx = _pinnedOrder.firstIndex(of: k) {
			_pinnedOrder.remove(at: idx)
		}
		_pinnedOrder.append(k)
		_pinned[k] = image

		if _pinnedOrder.count > _pinnedLimit {
			let evict = _pinnedOrder.removeFirst()
			_pinned[evict] = nil
		}
	}
}

@MainActor
final class FRAppIconLoader: ObservableObject {
	@Published private(set) var image: UIImage?
	private(set) var bundleURL: URL?
	private var task: Task<Void, Never>?

	func load(bundleURL: URL) {
		task?.cancel()
		if self.bundleURL != bundleURL {
			self.bundleURL = bundleURL
			image = nil
		}

		if let cached = FRIconCache.shared.image(for: bundleURL) {
			self.image = cached
			return
		}

		task = Task {
			let generated = await Task.detached(priority: .userInitiated) {
				return FRBundleIconFile.image(in: bundleURL) ?? iconTest(bundleURL)
			}.value

			guard !Task.isCancelled else { return }

			if let generated {
				FRIconCache.shared.insert(generated, for: bundleURL)
				self.image = generated
			}
		}
	}

	func cancel() {
		task?.cancel()
	}
}

struct FRAppIconView: View {
	private let app: AppInfoPresentable?
	private let size: CGFloat

	@StateObject private var loader = FRAppIconLoader()

	init(app: AppInfoPresentable? = nil, size: CGFloat = 87) {
		self.app = app
		self.size = size
	}


	private var _bundleURL: URL? {
		if let app {
			return Storage.shared.getAppDirectory(for: app)
		} else {
			return Bundle.main.bundleURL
		}
	}

	/// A fresh loader has `image == nil` until its async `.task` runs; reading the cache
	/// synchronously here shows an already-cached icon without a placeholder flash.
	private var _cachedImage: UIImage? {
		guard let bundleURL = _bundleURL else { return nil }
		if let cached = FRIconCache.shared.image(for: bundleURL) { return cached }
		// SideStore-style: read the icon file straight out of the stored
		// bundle. A small PNG read is cheap enough for the first frame and
		// avoids an async placeholder flash per row; IconServices rendering
		// (iconTest) is only the fallback for bundles with no icon file.
		if let fileIcon = FRBundleIconFile.image(in: bundleURL) {
			FRIconCache.shared.insert(fileIcon, for: bundleURL)
			return fileIcon
		}
		return nil
	}

	var body: some View {
		Group {
			if let image = _cachedImage ?? (loader.bundleURL == _bundleURL ? loader.image : nil) {
				Image(uiImage: image)
					.appIconStyle(size: size)
			} else {
				Image("App_Unknown")
					.appIconStyle(size: size)
			}
		}
		.task(id: _bundleURL?.path ?? "") {
			_load()
		}
		.onDisappear {
			loader.cancel()
		}
	}

	private func _load() {
		guard let bundleURL = _bundleURL else { return }

		loader.load(bundleURL: bundleURL)
	}
}

/// Renders an installed (device) app's icon from the system registry:
/// `InstalledAppState.icon(for:)` is the reliable source for an app this
/// sandbox does not own, and falls back to the source icon when unavailable.
struct FRInstalledAppIconView: View {
	let bundleID: String
	let localApp: AppInfoPresentable?
	let sourceIconURL: URL?
	let size: CGFloat

	var body: some View {
		// Always the device route first, even when a local Signed record
		// exists: it reads the memory/disk cache synchronously and falls
		// back to LSApplicationProxy, while the local bundle route renders
		// through IconServices asynchronously on every cold launch. The
		// local record is only the last-resort fallback inside.
		_InstalledDeviceIconBody(bundleID: bundleID, localApp: localApp, sourceIconURL: sourceIconURL, size: size)
	}
}

private struct _InstalledDeviceIconBody: View {
	let bundleID: String
	let localApp: AppInfoPresentable?
	let sourceIconURL: URL?
	let size: CGFloat

	@Environment(\.displayScale) private var displayScale
	@StateObject private var sourceLoader = SourceIconLoader()
	@State private var loadedIcon: UIImage?
	@State private var deviceLookupFinished = false

	var body: some View {
		Group {
			// Memory read only: no file IO or registry probe on the main thread.
			// The first-ever LSApplicationProxy probe runs on the main-thread
			// chunked queue and publishes through `InstalledAppState.iconUpdates`.
			if let image = InstalledAppState.cachedIcon(for: bundleID) ?? loadedIcon ?? sourceLoader.image {
				Image(uiImage: image)
					.appIconStyle(size: size)
			} else if deviceLookupFinished, let localApp {
				// Device registry came up empty; only then pay for
				// rendering the local bundle's icon. A source icon, if it
				// arrives later, still replaces it above.
				FRAppIconView(app: localApp, size: size)
			} else {
				Image("App_Unknown")
					.appIconStyle(size: size)
			}
		}
		.task(id: bundleID) {
			deviceLookupFinished = false
			if let cached = InstalledAppState.cachedIcon(for: bundleID) {
				loadedIcon = cached
				deviceLookupFinished = true
				return
			}
			loadedIcon = nil
			let scale = displayScale
			// Fast path: disk cache read off the main thread.
			let diskIcon = await Task.detached(priority: .userInitiated) {
				InstalledAppState.cachedOrDiskIcon(for: bundleID)
			}.value
			guard !Task.isCancelled else { return }
			if let diskIcon {
				loadedIcon = diskIcon
				deviceLookupFinished = true
				return
			}
			// Disk miss: join the main-thread chunked registry probe queue
			// (deduplicated); the result arrives through `iconUpdates`.
			InstalledAppState.requestRegistryIcon(for: bundleID, scale: scale)
		}
		.onReceive(InstalledAppState.iconUpdates) { update in
			guard update.bundleID == bundleID else { return }
			deviceLookupFinished = true
			if let image = update.image {
				loadedIcon = image
			} else if loadedIcon == nil, let sourceIconURL {
				sourceLoader.load(bundleID: bundleID, url: sourceIconURL)
			}
		}
		.onDisappear {
			sourceLoader.cancel()
		}
	}
}

/// Reads the primary icon file declared in a bundle's Info.plist
/// (`CFBundleIcons` → `CFBundlePrimaryIcon` → `CFBundleIconFiles`), the way
/// AltStore/SideStore load installed-app icons from the stored bundle.
/// Returns nil for bundles whose icon lives only in Assets.car.
enum FRBundleIconFile {
	static func image(in bundleURL: URL) -> UIImage? {
		let infoURL = bundleURL.appendingPathComponent("Info.plist")
		guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any] else { return nil }

		var names: [String] = []
		for iconsKey in ["CFBundleIcons", "CFBundleIcons~ipad"] {
			if let icons = info[iconsKey] as? [String: Any],
			   let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
			   let files = primary["CFBundleIconFiles"] as? [String] {
				names.append(contentsOf: files)
			}
		}
		if let single = info["CFBundleIconFile"] as? String { names.append(single) }
		if let files = info["CFBundleIconFiles"] as? [String] { names.append(contentsOf: files) }

		// Largest declared size first; try retina suffixes before the base name.
		for name in names.reversed() {
			let base = (name as NSString).deletingPathExtension
			for candidate in ["\(base)@3x.png", "\(base)@2x.png", "\(base).png", "\(base)@3x~ipad.png", "\(base)@2x~ipad.png"] {
				let url = bundleURL.appendingPathComponent(candidate)
				if let image = UIImage(contentsOfFile: url.path) {
					return image
				}
			}
		}
		return nil
	}
}
