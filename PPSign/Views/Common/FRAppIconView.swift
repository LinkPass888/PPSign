//
//  FRAppIconView.swift
//  PPSign
//
//  Created by samara on 18.04.2025.
//

import SwiftUI

enum FRIconAppearance: Int {
	case light = 0
	case dark = 1
}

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

	private func key(url: URL, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) -> NSString {
		"\(url.path)#\(appearance.rawValue)#\(tint)#\(isTinted)#\(dynamic)" as NSString
	}

	private func key(bundleID: String, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) -> NSString {
		"bundle:\(bundleID)#\(appearance.rawValue)#\(tint)#\(isTinted)#\(dynamic)" as NSString
	}

	func image(for url: URL, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) -> UIImage? {
		let k = key(url: url, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
		return cachedImage(forKey: k)
	}

	func image(forBundleID bundleID: String, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) -> UIImage? {
		let k = key(bundleID: bundleID, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
		return cachedImage(forKey: k)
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

	func insert(_ image: UIImage, for url: URL, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) {
		let k = key(url: url, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
		store(image, forKey: k)
	}

	func insert(_ image: UIImage, forBundleID bundleID: String, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) {
		let k = key(bundleID: bundleID, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
		store(image, forKey: k)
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

	func load(bundleURL: URL, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) {
		task?.cancel()
		if self.bundleURL != bundleURL {
			self.bundleURL = bundleURL
			image = nil
		}

		if let cached = FRIconCache.shared.image(for: bundleURL, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic) {
			self.image = cached
			return
		}

		task = Task {
			let generated = await Task.detached(priority: .userInitiated) {
				return iconTest(bundleURL)
			}.value

			guard !Task.isCancelled else { return }

			if let generated {
				FRIconCache.shared.insert(generated, for: bundleURL, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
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

	@Environment(\.colorScheme) private var colorScheme
	@StateObject private var loader = FRAppIconLoader()

	@AppStorage("Feather.userTintColor") private var selectedColorHex: String = Color.defaultUserTintHex
	@AppStorage("Feather.shouldTintIcons") private var shouldTintIcons: Bool = false
	@AppStorage("Feather.shouldChangeIconsBasedOffStyle") private var shouldChangeIconsBasedOffStyle: Bool = false

	init(app: AppInfoPresentable? = nil, size: CGFloat = 87) {
		self.app = app
		self.size = size
	}

	private var appearance: FRIconAppearance {
		colorScheme == .dark ? .dark : .light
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
		return FRIconCache.shared.image(
			for: bundleURL,
			appearance: appearance,
			tint: selectedColorHex,
			isTinted: shouldTintIcons,
			dynamic: shouldChangeIconsBasedOffStyle
		)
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
		.task(id: "\(_bundleURL?.path ?? "")\(appearance.rawValue)\(selectedColorHex)\(shouldTintIcons)\(shouldChangeIconsBasedOffStyle)") {
			_load()
		}
		.onDisappear {
			loader.cancel()
		}
	}

	private func _load() {
		guard let bundleURL = _bundleURL else { return }

		loader.load(
			bundleURL: bundleURL,
			appearance: appearance,
			tint: selectedColorHex,
			isTinted: shouldTintIcons,
			dynamic: shouldChangeIconsBasedOffStyle
		)
	}
}

/// Renders an installed (device) app's icon: the device registry's rendered
/// icon is the reliable source for an app this sandbox does not own, with
/// the Dynamic Icons / Tinted Icons settings applied through the tint wash.
/// IconServices by bundle ID cannot resolve other apps' assets here and only
/// returns a white-grid placeholder, so it is never allowed to replace the
/// registry icon.
@MainActor
final class FRInstalledAppIconLoader: ObservableObject {
	@Published private(set) var image: UIImage?
	private var task: Task<Void, Never>?
	private var bundleID: String?

	func load(bundleID: String, appearance: FRIconAppearance, tint: String, isTinted: Bool, dynamic: Bool) {
		if self.bundleID != bundleID {
			self.bundleID = bundleID
			image = nil
		}
		task?.cancel()

		if let cached = FRIconCache.shared.image(forBundleID: bundleID, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic) {
			image = cached
			return
		}

		if let registryIcon = InstalledAppState.icon(for: bundleID) {
			let resolved = isTinted ? Self._tintedFallback(registryIcon, hex: tint) : registryIcon
			FRIconCache.shared.insert(resolved, forBundleID: bundleID, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
			image = resolved
			return
		}

		// No registry icon (e.g. the registry lookup missed the installed copy):
		// try IconServices by bundle ID, which rejects placeholder output.
		task = Task {
			let generated: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
				return iconForBundleIdentifier(bundleID)
			}.value

			guard !Task.isCancelled else { return }
			if let generated {
				FRIconCache.shared.insert(generated, forBundleID: bundleID, appearance: appearance, tint: tint, isTinted: isTinted, dynamic: dynamic)
				self.image = generated
			}
		}
	}

	/// Lightweight tint fallback for the registry icon: keeps the icon's shape
	/// and details and washes it with the user's tint, so the tinted toggle
	/// still looks consistent when IconServices returns nothing.
	private static func _tintedFallback(_ image: UIImage, hex: String) -> UIImage {
		let tint = UIColor(Color(hex: hex))
		let format = UIGraphicsImageRendererFormat.default()
		format.scale = image.scale
		format.opaque = false
		let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
		return renderer.image { context in
			let rect = CGRect(origin: .zero, size: image.size)
			image.draw(in: rect)
			context.cgContext.setBlendMode(.sourceAtop)
			tint.withAlphaComponent(0.6).setFill()
			context.cgContext.fill(rect)
		}
	}

	func cancel() {
		task?.cancel()
	}
}

/// Icon for a sideloaded device row: the local record's icon when PPSign signed
/// it here, otherwise the installed bundle's icon (dynamic/tinted aware) with
/// the device registry / source icon as fallbacks.
struct FRInstalledAppIconView: View {
	let bundleID: String
	let localApp: AppInfoPresentable?
	let sourceIconURL: URL?
	let size: CGFloat

	@ViewBuilder
	var body: some View {
		if let localApp {
			FRAppIconView(app: localApp, size: size)
		} else {
			_InstalledDeviceIconBody(bundleID: bundleID, sourceIconURL: sourceIconURL, size: size)
		}
	}
}

private struct _InstalledDeviceIconBody: View {
	let bundleID: String
	let sourceIconURL: URL?
	let size: CGFloat

	@Environment(\.colorScheme) private var colorScheme
	@StateObject private var loader = FRInstalledAppIconLoader()
	@StateObject private var sourceLoader = SourceIconLoader()

	@AppStorage("Feather.userTintColor") private var selectedColorHex: String = Color.defaultUserTintHex
	@AppStorage("Feather.shouldTintIcons") private var shouldTintIcons: Bool = false
	@AppStorage("Feather.shouldChangeIconsBasedOffStyle") private var shouldChangeIconsBasedOffStyle: Bool = false

	private var appearance: FRIconAppearance {
		colorScheme == .dark ? .dark : .light
	}

	var body: some View {
		Group {
			if let image = loader.image ?? sourceLoader.image {
				Image(uiImage: image)
					.appIconStyle(size: size)
			} else {
				RoundedRectangle(cornerRadius: size * 0.2337, style: .continuous)
					.fill(Color(.quaternarySystemFill))
					.frame(width: size, height: size)
					.overlay {
						Image(systemName: "app.dashed")
							.font(.title2)
							.foregroundStyle(.secondary)
					}
			}
		}
		.task(id: "\(bundleID)|\(appearance.rawValue)|\(selectedColorHex)|\(shouldTintIcons)|\(shouldChangeIconsBasedOffStyle)") {
			loader.load(
				bundleID: bundleID,
				appearance: appearance,
				tint: selectedColorHex,
				isTinted: shouldTintIcons,
				dynamic: shouldChangeIconsBasedOffStyle
			)
			if loader.image == nil, let sourceIconURL {
				sourceLoader.load(bundleID: bundleID, url: sourceIconURL)
			}
		}
		.onDisappear {
			loader.cancel()
			sourceLoader.cancel()
		}
	}
}
