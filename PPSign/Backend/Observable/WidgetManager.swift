//
//  WidgetManager.swift
//  PPSign
//

import UIKit
import Combine
import WidgetKit
import BackgroundTasks
import Nuke

@MainActor
final class WidgetManager {
	static let shared = WidgetManager()

	nonisolated static let refreshTask = "com.linkpass.ppsign.background.refresh"

	private static let _maxUpdates = 8
	private static let _maxDownloads = 4
	nonisolated private static let _updateKinds: Set<String> = ["updates", "overview"]
	nonisolated private static let _refreshInterval: TimeInterval = 4 * 3600

	private var _cancellables = Set<AnyCancellable>()
	private var _icons: [String: Data] = [:]
	private var _refresh: Task<Void, Never>?

	private init() {}

	func start() {
		AppUpdateChecker.shared.$updates
			.dropFirst()
			.debounce(for: .seconds(1), scheduler: RunLoop.main)
			.sink { [weak self] _ in Task { await self?.refresh() } }
			.store(in: &_cancellables)

		let downloads = DownloadManager.shared.$downloads
			.map { downloads in [downloads.count, downloads.filter(\.isPaused).count, downloads.filter(\.isImporting).count] }
			.removeDuplicates()
			.dropFirst()
		downloads
			.debounce(for: .seconds(1), scheduler: RunLoop.main)
			.merge(with: downloads.debounce(for: .seconds(5), scheduler: RunLoop.main))
			.sink { [weak self] _ in Task { await self?.refresh() } }
			.store(in: &_cancellables)

		SourcesViewModel.shared.$sources
			.dropFirst()
			.debounce(for: .seconds(2), scheduler: RunLoop.main)
			.sink { [weak self] _ in Task { await self?.refresh() } }
			.store(in: &_cancellables)

		NotificationCenter.default.publisher(for: InstalledAppState.deviceAppsDidChange)
			.debounce(for: .seconds(1), scheduler: RunLoop.main)
			.sink { [weak self] _ in Task { await self?.refresh() } }
			.store(in: &_cancellables)

		Task { await refresh() }
	}

	/// One after another, a slow older one would save over newer data
	func refresh(reloads: Bool = false) async {
		let previous = _refresh
		let task = Task {
			await previous?.value
			await _update(reloads: reloads)
		}
		_refresh = task
		await task.value
	}

	private func _update(reloads: Bool) async {
		guard Storage.shared.loadError == nil else { return }
		let old = await Task.detached(priority: .utility) { WidgetSnapshot.load() }.value
		var new = old ?? WidgetSnapshot()

		let appleIDApps = _appleIDApps()
		new.appleIDApps = appleIDApps
		new.appleID = appleIDApps.first

		// Nothing is known about updates until the repositories are in
		if !SourcesViewModel.shared.sources.isEmpty {
			let updates = AppUpdateChecker.shared.updates
			new.updateCount = updates.count
			new.updates = []
			for update in updates.prefix(Self._maxUpdates) {
				new.updates.append(.init(id: update.id, name: update.name, version: update.best.version, icon: await _icon(for: update)))
			}
		}

		new.downloads = await _downloads()

		let hasChanged = new != old
		if hasChanged {
			let snapshot = new
			await Task.detached(priority: .utility) { snapshot.save() }.value
		}
		if hasChanged || reloads { Self.reload() }
	}

	nonisolated static func reload() {
		WidgetCenter.shared.reloadAllTimelines()
	}

	// MARK: Apple ID

	/// How long an Apple ID provisioning profile lasts.
	private static let _profileLifetime: TimeInterval = 7 * 24 * 3600

	/// Every Apple ID signed app, the one whose profile ends first at the front.
	/// A signed record with no certificate was signed with the Apple ID; the
	/// device enumeration adds installed apps and their real profile expiry when
	/// there is one.
	private func _appleIDApps() -> [WidgetSnapshot.AppleID] {
		struct Candidate {
			var name: String
			var bundleID: String
			var expiration: Date
		}
		let teams = Set(AppleAccountStore.accounts.compactMap(\.teamID))
		let team = AppleAccountStore.selected?.teamID
		var candidates: [String: Candidate] = [:]

		func add(name: String?, bundleID: String, expiration: Date) {
			let key = Self._sourceBundleID(bundleID, teams: teams)
			let display = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
			let label = display.isEmpty ? bundleID : display
			if var existing = candidates[key] {
				if existing.name == existing.bundleID, label != bundleID { existing.name = label }
				existing.expiration = max(existing.expiration, expiration)
				candidates[key] = existing
			} else {
				candidates[key] = Candidate(name: label, bundleID: bundleID, expiration: expiration)
			}
		}

		for case let app as Signed in Storage.shared.getAllApps() where app.certificate == nil {
			guard let id = app.identifier else { continue }
			// Apple ID signing installs as `<bundleID>.<TeamID>`.
			let resigned = team.map { id.hasSuffix("." + $0) ? id : id + "." + $0 } ?? id
			var expiration = ProfileExpiryStore.expiry(for: resigned) ?? ProfileExpiryStore.expiry(for: id)
			if expiration == nil, let date = app.date {
				// Never refreshed: 7 days from signing.
				expiration = date.addingTimeInterval(Self._profileLifetime)
			}
			guard let expiration else { continue }
			add(name: app.name, bundleID: resigned, expiration: expiration)
		}

		for app in InstalledAppState.cachedDeviceApps {
			let isAppleID = (app.teamID.map { teams.contains($0) } ?? false)
				|| teams.contains { app.bundleID.hasSuffix("." + $0) }
				|| SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
			guard isAppleID else { continue }
			guard let expiration = [app.profileExpiry, ProfileExpiryStore.expiry(for: app.bundleID)]
				.compactMap({ $0 }).max() else { continue }
			add(name: app.name, bundleID: app.bundleID, expiration: expiration)
		}

		// Tie-break by bundle ID so equal expiries keep a stable order and do not
		// look changed and trigger needless widget reloads.
		return candidates.values
			.sorted { lhs, rhs in
				if lhs.expiration != rhs.expiration { return lhs.expiration < rhs.expiration }
				return lhs.bundleID < rhs.bundleID
			}
			.map { WidgetSnapshot.AppleID(name: $0.name, bundleID: $0.bundleID, expiration: $0.expiration) }
	}

	/// `<bundleID>.<TeamID>` back to the bundle ID the app was signed from.
	private static func _sourceBundleID(_ bundleID: String, teams: Set<String>) -> String {
		for team in teams where !team.isEmpty && bundleID.hasSuffix("." + team) {
			return String(bundleID.dropLast(team.count + 1))
		}
		return bundleID
	}

	private func _downloads() async -> [WidgetSnapshot.Download] {
		let manager = DownloadManager.shared
		let running = manager.activeNetworkDownloads.count
		var result: [WidgetSnapshot.Download] = []

		for download in manager.downloads.prefix(Self._maxDownloads) {
			var item = WidgetSnapshot.Download(id: download.id, name: download.fileName, icon: await _icon(at: download.iconURL), state: .running)
			switch download.phase {
			case .paused: item.state = .paused
			case .importing, .signing, .installing, .completed: item.state = .processing
			case .queued, .downloading:
				let rate = Double(manager.currentDownloadSpeed) / Double(max(running, 1))
				if rate > 0, download.totalBytes > download.bytesDownloaded {
					item.start = .now - Double(download.bytesDownloaded) / rate
					item.end = .now + Double(download.totalBytes - download.bytesDownloaded) / rate
				}
			}
			result.append(item)
		}
		for record in DownloadHistory.shared.records {
			guard result.count < Self._maxDownloads else { break }
			guard !result.contains(where: { $0.name == record.fileName }) else { continue }
			let saved = DownloadHistory.shared.iconURL(for: record)
			let icon = FileManager.default.fileExists(atPath: saved.path) ? saved : record.iconURL
			result.append(.init(id: record.id, name: record.fileName, icon: await _icon(at: icon), state: record.failed ? .failed : .finished))
		}
		return result
	}

	private func _icon(at url: URL?) async -> Data? {
		guard let url else { return nil }
		if let icon = _icons[url.absoluteString] { return icon }
		let icon: Data?
		if url.isFileURL {
			icon = await Task.detached(priority: .utility) {
				UIImage(contentsOfFile: url.path).map(Self._thumbnail)
			}.value
		} else {
			let image = try? await ImagePipeline.shared.image(for: url)
			icon = await Task.detached(priority: .utility) { image.map(Self._thumbnail) }.value
		}
		_icons[url.absoluteString] = icon
		return icon
	}

	nonisolated private static func _thumbnail(_ image: UIImage) -> Data {
		let size = CGSize(width: 90, height: 90)
		let format = UIGraphicsImageRendererFormat()
		format.scale = 1
		format.preferredRange = .standard
		return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
	}

	private func _icon(for update: AppUpdate) async -> Data? {
		if let icon = _icons[update.libraryUUID] { return icon }
		guard
			let app = AppUpdateChecker.shared.libraryApp(for: update),
			let directory = Storage.shared.getAppDirectory(for: app)
		else { return nil }

		let icon = await Task.detached(priority: .utility) { iconTest(directory).map(Self._thumbnail) }.value
		_icons[update.libraryUUID] = icon
		return icon
	}

	// MARK: Background refresh

	/// Repositories are only checked in the background for widgets that show updates
	nonisolated static func scheduleRefresh() {
		WidgetCenter.shared.getCurrentConfigurations { result in
			guard let widgets = try? result.get(), widgets.contains(where: { _updateKinds.contains($0.kind) }) else { return }
			let request = BGAppRefreshTaskRequest(identifier: refreshTask)
			request.earliestBeginDate = Date(timeIntervalSinceNow: _refreshInterval)
			try? BGTaskScheduler.shared.submit(request)
		}
	}

	func refreshInBackground() async {
		await SourcesViewModel.shared.refreshStale(Storage.shared.getSources())
		AppUpdateChecker.shared.recompute()
		await refresh()
	}
}
