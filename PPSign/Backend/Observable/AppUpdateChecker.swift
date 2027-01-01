import Foundation
import Combine
import CoreData
import AltSourceKit

struct AppUpdate: Identifiable, Sendable {
	struct Candidate: Identifiable, Sendable {
		let sourceID: String
		let sourceName: String
		let repository: ASRepository
		let app: ASRepository.App

		var id: String { sourceID + "/" + app.currentUniqueId }
		var version: String { app.currentVersion ?? "" }

		func matches(_ pin: AppOrigin) -> Bool {
			sourceID == pin.source && app.name == pin.name
		}
	}

	let id: String
	let name: String
	let installedVersion: String
	let libraryUUID: String
	let libraryUUIDs: [String]
	let candidates: [Candidate]
	let isPinned: Bool

	var best: Candidate { candidates[0] }

	/// The on-device bundle ID when this update was matched from device
	/// enumeration ("device:<bundleID>"), which can carry a team suffix.
	var deviceBundleID: String? {
		guard libraryUUID.hasPrefix("device:") else { return nil }
		return String(libraryUUID.dropFirst("device:".count))
	}

	func scoped(to sourceIDs: Set<String>) -> AppUpdate? {
		let scoped = candidates.filter { sourceIDs.contains($0.sourceID) }
		guard !scoped.isEmpty else { return nil }
		return AppUpdate(
			id: id,
			name: name,
			installedVersion: installedVersion,
			libraryUUID: libraryUUID,
			libraryUUIDs: libraryUUIDs,
			candidates: scoped,
			isPinned: isPinned && scoped[0].id == best.id
		)
	}
}

@MainActor
final class AppUpdateChecker: ObservableObject {
	static let shared = AppUpdateChecker()
	static let newestKey = "PPSign.updateToNewest"
	static let singleSourceKey = "PPSign.updateSingleSourceDirectly"
	static let launchCheckKey = "PPSign.checkUpdatesOnLaunch"
	static let groupKey = "PPSign.groupUpdatesByApp"
	static let updateAllKey = "PPSign.showsUpdateAll"

	@Published private(set) var updates: [AppUpdate] = []
	@Published private(set) var pins: [String: AppOrigin]

	private(set) var libraryKeys: Set<String> = []
	private var _candidateUniqueIDs: Set<String> = []
	private var _byLibraryUUID: [String: AppUpdate] = [:]
	private var _sourceIDs: [String: String] = [:]
	private var _didPrune = false
	private var _task: Task<Void, Never>?
	private var _cancellables = Set<AnyCancellable>()
	private let _trigger = PassthroughSubject<Void, Never>()

	private static let _pinsKey = "PPSign.updatePins"

	var updateCount: Int { updates.count }

	private init() {
		pins = UserDefaults.standard.data(forKey: Self._pinsKey)
			.flatMap { try? JSONDecoder().decode([String: AppOrigin].self, from: $0) } ?? [:]

		let library = NotificationCenter.default
			.publisher(for: .NSManagedObjectContextObjectsDidChange, object: Storage.shared.context)
			.filter(Self._touchesLibrary)
			.map { _ in }

		Publishers.MergeMany(
			SourcesViewModel.shared.$sources.map { _ in }.eraseToAnyPublisher(),
			library.eraseToAnyPublisher(),
			InstallHistory.shared.$records.map { _ in }.eraseToAnyPublisher(),
			NotificationCenter.default.publisher(for: .skippedUpdatesChanged).map { _ in }.eraseToAnyPublisher(),
			NotificationCenter.default.publisher(for: AppOrigins.didChange).map { _ in }.eraseToAnyPublisher(),
			NotificationCenter.default.publisher(for: InstalledAppState.deviceAppsDidChange).map { _ in }.eraseToAnyPublisher(),
			SourceCollections.shared.$hiddenApps.removeDuplicates().map { _ in }.eraseToAnyPublisher(),
			_trigger.eraseToAnyPublisher()
		)
		.debounce(for: .milliseconds(300), scheduler: RunLoop.main)
		.sink { [weak self] in self?._recompute() }
		.store(in: &_cancellables)
	}

	// MARK: Queries

	func update(for app: AppInfoPresentable) -> AppUpdate? {
		app.uuid.flatMap { _byLibraryUUID[$0] }
	}

	func hasUpdate(forUniqueID uniqueID: String) -> Bool {
		_candidateUniqueIDs.contains(uniqueID)
	}

	/// Whether any source already offers a newer build of this app (matched by
	/// bundle ID), even when the specific entry being shown is an older one.
	func hasUpdate(forBundleID bundleID: String) -> Bool {
		guard !bundleID.isEmpty else { return false }
		return updates.contains { update in
			update.id == bundleID || update.candidates.contains { $0.app.id == bundleID }
		}
	}

	func updates(in sourceIDs: Set<String>) -> [AppUpdate] {
		updates.compactMap { $0.scoped(to: sourceIDs) }
	}

	func libraryApp(for update: AppUpdate) -> AppInfoPresentable? {
		Storage.shared.app(withUuid: update.libraryUUID)
	}

	/// Real bundle IDs linked to a source app. GitHub repository sources
	/// synthesize `app.id` (`github.owner.repo`), which never matches a device
	/// bundle ID: install history keeps the real ID and its source link even
	/// after the library package is deleted, and AppOrigins is the fallback
	/// for records predating it.
	func realBundleIDs(for app: ASRepository.App, source: ASRepository) -> [String] {
		let sourceID = SourcesViewModel.shared.sourceID(for: source)
		let appIDs = Set([app.id, app.currentUniqueId].compactMap { $0 })
		var ids: [String] = []

		for record in InstallHistory.shared.records {
			guard
				record.appID.map({ appIDs.contains($0) }) == true
					|| (sourceID != nil && record.sourceID == sourceID
						&& (app.name == record.name || app.currentName == record.name))
			else { continue }
			guard let id = record.originalIdentifier ?? record.identifier, !id.isEmpty else { continue }
			if !ids.contains(id) { ids.append(id) }
		}

		let origins = AppOrigins.shared.all
		for libraryApp in Storage.shared.getAllApps() {
			guard
				let uuid = libraryApp.uuid,
				let origin = origins[uuid],
				origin.appID.map({ appIDs.contains($0) }) == true
					|| (sourceID != nil && origin.source == sourceID
						&& (origin.name == app.name || origin.name == app.currentName))
			else { continue }
			guard let id = libraryApp.originalIdentifier ?? libraryApp.identifier, !id.isEmpty else { continue }
			if !ids.contains(id) { ids.append(id) }
		}
		return ids
	}

	func origin(for app: ASRepository.App, source: String? = nil, version: String? = nil) -> AppOrigin? {
		(source ?? _sourceIDs[app.currentUniqueId]).map {
			AppOrigin(source: $0, appID: app.id, name: app.name, version: version ?? app.currentVersion)
		}
	}

	// MARK: Actions

	func isAutomatic(_ update: AppUpdate) -> Bool {
		let defaults = UserDefaults.standard
		return update.isPinned
			|| defaults.bool(forKey: Self.newestKey)
			|| (update.candidates.count == 1 && defaults.object(forKey: Self.singleSourceKey) as? Bool ?? true)
	}

	/// False: caller should show the picker.
	@discardableResult
	func autoUpdate(_ update: AppUpdate) -> Bool {
		guard isAutomatic(update) else { return false }
		DownloadManager.shared.startDownload(for: update.best.app, from: update.best.sourceID)
		return true
	}

	func pin(_ candidate: AppUpdate.Candidate?, for key: String) {
		pins[key] = candidate.map {
			AppOrigin(source: $0.sourceID, appID: $0.app.id, name: $0.app.name, version: nil)
		}
		UserDefaults.standard.set(try? JSONEncoder().encode(pins), forKey: Self._pinsKey)
		_trigger.send()
	}

	func isPinned(_ candidate: AppUpdate.Candidate, for key: String) -> Bool {
		pins[key].map(candidate.matches) ?? false
	}

	// MARK: Compute

	func recompute() { _recompute() }

	private func _recompute() {
		let sources = SourcesViewModel.shared.sources.compactMap { source, repo in
			source.identifier.map { SourceSnapshot(id: $0, name: source.name ?? repo.name ?? "", repository: repo) }
		}
		let origins = AppOrigins.shared.all
		let library = Storage.shared.getAllApps().compactMap { LibraryEntry($0, origins: origins) }
		let history = InstallHistory.shared.records.compactMap { record -> HistoryEntry? in
			guard let appID = record.appID, !appID.isEmpty,
			      let key = record.originalIdentifier ?? record.identifier, !key.isEmpty
			else { return nil }
			return HistoryEntry(
				appID: appID, key: key, name: record.name,
				sourceID: record.sourceID, version: record.version
			)
		}
		let input = Input(
			sources: sources,
			library: library,
			history: history,
			ignored: SkippedUpdatesManager.shared.bundleIDs,
			hidden: SourceCollections.shared.hiddenApps,
			pins: pins,
			teamIDs: AppleAccountStore.accounts.compactMap(\.teamID)
		)

		_task?.cancel()
		_task = Task {
			let result = await Task.detached(priority: .utility) { Self._compute(input) }.value
			guard !Task.isCancelled else { return }

			if !_didPrune, !result.libraryUUIDs.isEmpty {
				_didPrune = true
				AppOrigins.shared.prune(keeping: result.libraryUUIDs)
			}
			_sourceIDs = result.sourceIDs
			self.libraryKeys = result.libraryKeys
			_candidateUniqueIDs = Set(result.updates.flatMap { update in
				update.candidates.map { $0.app.currentUniqueId }
			})
			_byLibraryUUID = result.updates.reduce(into: [:]) { map, update in
				for uuid in update.libraryUUIDs { map[uuid] = update }
			}
			updates = result.updates
		}
	}

	private static func _touchesLibrary(_ note: Notification) -> Bool {
		[NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey].contains { key in
			(note.userInfo?[key] as? Set<NSManagedObject>)?.contains { $0 is Signed || $0 is Imported } == true
		}
	}

	private struct SourceSnapshot: Sendable {
		let id: String
		let name: String
		let repository: ASRepository
	}

	private struct LibraryEntry: Sendable {
		let uuid: String
		let key: String
		let name: String
		let version: String
		let origin: AppOrigin?

		// Tweaked builds misreport their bundle version, so the origin version
		// wins unless the device really has a newer one (for example an update
		// sideloaded from outside the library).
		var installedVersion: String {
			guard let originVersion = origin?.version, !originVersion.isEmpty else { return version }
			return AppUpdateChecker.isNewerVersion(version, than: originVersion) ? version : originVersion
		}

		init(uuid: String, key: String, name: String, version: String, origin: AppOrigin?) {
			self.uuid = uuid
			self.key = key
			self.name = name
			self.version = version
			self.origin = origin
		}

		init?(_ app: AppInfoPresentable, origins: [String: AppOrigin]) {
			guard
				let uuid = app.uuid,
				let key = app.originalIdentifier ?? app.identifier, !key.isEmpty,
				let version = app.version
			else {
				return nil
			}
			self.uuid = uuid
			self.key = key
			self.name = app.name ?? key
			self.version = version
			self.origin = origins[uuid]
		}
	}

	private struct HistoryEntry: Sendable {
		let appID: String
		let key: String
		let name: String
		let sourceID: String?
		let version: String?
	}

	private struct Input: Sendable {
		let sources: [SourceSnapshot]
		let library: [LibraryEntry]
		let history: [HistoryEntry]
		let ignored: Set<String>
		let hidden: Set<String>
		let pins: [String: AppOrigin]
		let teamIDs: [String]
	}

	private enum InstalledMatch {
		case found(bundleID: String, state: InstalledAppState)
		case none
	}

	private struct Output: Sendable {
		let updates: [AppUpdate]
		let sourceIDs: [String: String]
		let libraryKeys: Set<String>
		let libraryUUIDs: Set<String>
	}

	private struct Group {
		let key: String
		let entries: [LibraryEntry]
		let top: LibraryEntry
		var candidates: [AppUpdate.Candidate] = []
	}

	nonisolated private static func _compute(_ input: Input) -> Output {
		// Everything that queries the device registry or decodes the cached
		// enumeration runs here, off the main thread.
		let installedIndex = InstalledAppState.bundleIndex()
		let deviceIndex = InstalledAppState.InstalledDeviceIndex(apps: InstalledAppState.cachedDeviceApps)
		var installedCache: [String: InstalledMatch] = [:]
		func installedMatch(_ id: String) -> InstalledMatch {
			if let cached = installedCache[id] { return cached }
			let match: InstalledMatch
			if let installed = InstalledAppState.installedSourceApp(id, index: installedIndex, teamIDs: input.teamIDs) {
				match = .found(bundleID: installed.bundleID, state: installed.state)
			} else {
				match = .none
			}
			installedCache[id] = match
			return match
		}
		func installedVersion(_ id: String) -> (bundleID: String, version: String)? {
			if let device = deviceIndex.app(for: id) {
				if let version = device.version { return (device.bundleID, version) }
			}
			if case .found(let bundleID, let state) = installedMatch(id), let version = state.version {
				return (bundleID, version)
			}
			return nil
		}

		var library = input.library
		let libraryKeys = Set(library.map(\.key))
		var deviceEntryUUIDs: Set<String> = []
		// Install history first: each signed record keeps the real bundle ID
		// and its source app link (appID) even after the library package is
		// deleted, so a GitHub repository source can still match its app.
		// A key the library still holds keeps its library record instead.
		for record in input.history {
			let key = record.key
			guard !libraryKeys.contains(key) else { continue }
			guard let installed = installedVersion(key) else { continue }
			guard deviceEntryUUIDs.insert("device:\(installed.bundleID)").inserted else { continue }
			library.append(LibraryEntry(
				uuid: "device:\(installed.bundleID)",
				key: key,
				name: record.name,
				version: installed.version,
				origin: AppOrigin(
					source: record.sourceID,
					appID: record.appID,
					name: record.name,
					version: record.version
				)
			))
		}
		var seen: Set<String> = []
		for source in input.sources {
			for app in source.repository.apps {
				guard let id = app.id, seen.insert(id).inserted else { continue }
				guard let installed = installedVersion(id) else { continue }
				guard deviceEntryUUIDs.insert("device:\(installed.bundleID)").inserted else { continue }
				library.append(LibraryEntry(
					uuid: "device:\(installed.bundleID)",
					key: id,
					name: app.currentName,
					version: installed.version,
					origin: nil
				))
			}
		}

		var groups: [String: Group] = Dictionary(grouping: library, by: \.key).mapValues { entries in
			// The device copy decides: a newer imported-but-not-installed
			// package must not hide the update, and cleaning the old
			// package must not lose it.
			let top = entries.first { $0.uuid.hasPrefix("device:") }
				?? entries.max { isNewerVersion($1.installedVersion, than: $0.installedVersion) }!
			return Group(key: top.key, entries: entries, top: top)
		}

		var keysByAppID: [String: [String]] = [:]
		for group in groups.values {
			for id in Set([group.key] + group.entries.compactMap(\.origin?.appID)) {
				keysByAppID[id, default: []].append(group.key)
			}
		}

		var sourceIDs: [String: String] = [:]
		for source in input.sources {
			for app in source.repository.apps {
				sourceIDs[app.currentUniqueId] = source.id

				guard
					let keys = app.id.flatMap({ keysByAppID[$0] }),
					!SourceCollections.isHidden(app, in: source.repository, hidden: input.hidden)
				else { continue }

				let candidate = AppUpdate.Candidate(sourceID: source.id, sourceName: source.name, repository: source.repository, app: app)
				for key in keys { groups[key]?.candidates.append(candidate) }
			}
		}

		let updates = groups.values.compactMap { group -> AppUpdate? in
			let ignored = input.ignored.contains(group.key) || group.entries.contains { $0.origin?.appID.map(input.ignored.contains) == true }
			guard !ignored else { return nil }

			var seen: Set<String> = []
			var candidates = group.candidates
				.filter { isNewerVersion($0.version, than: group.top.installedVersion) && seen.insert($0.id).inserted }
				.sorted(by: _isPreferred)

			let pin = input.pins[group.key]
			let pinnedExists = pin.map { pin in group.candidates.contains { $0.matches(pin) } } ?? false
			if let pin, pinnedExists {
				guard let index = candidates.firstIndex(where: { $0.matches(pin) }) else { return nil }
				candidates.insert(candidates.remove(at: index), at: 0)
			}

			guard !candidates.isEmpty else { return nil }

			return AppUpdate(
				id: group.key,
				name: group.top.name,
				installedVersion: group.top.installedVersion,
				libraryUUID: group.top.uuid,
				libraryUUIDs: group.entries.map(\.uuid),
				candidates: candidates,
				isPinned: pinnedExists
			)
		}
		.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

		return Output(
			updates: updates,
			sourceIDs: sourceIDs,
			libraryKeys: Set(groups.keys),
			libraryUUIDs: Set(library.map(\.uuid))
		)
	}

	nonisolated private static func _isPreferred(_ lhs: AppUpdate.Candidate, _ rhs: AppUpdate.Candidate) -> Bool {
		if isNewerVersion(lhs.version, than: rhs.version) { return true }
		if isNewerVersion(rhs.version, than: lhs.version) { return false }
		return (lhs.app.currentDate?.date ?? .distantPast) > (rhs.app.currentDate?.date ?? .distantPast)
	}

	// MARK: Versions

	// "1.2 (tweak 3.0)" reads as 1.2.
	nonisolated static func isNewerVersion(_ new: String, than old: String) -> Bool {
		VersionComparator.isNewer(new, than: old)
	}
}

/// Shared dotted-version comparison. Leading non-numeric text (e.g. "v") and
/// trailing text (e.g. "1.2 (tweak 3.0)") are ignored, so all callers read the
/// same numeric components.
enum VersionComparator {
	static func compare(_ a: String, _ b: String) -> ComparisonResult {
		let lhs = components(a)
		let rhs = components(b)

		for i in 0..<max(lhs.count, rhs.count) {
			let l = i < lhs.count ? lhs[i] : 0
			let r = i < rhs.count ? rhs[i] : 0
			if l != r { return l < r ? .orderedAscending : .orderedDescending }
		}
		return .orderedSame
	}

	static func isNewer(_ a: String, than b: String) -> Bool {
		compare(a, b) == .orderedDescending
	}

	private static func components(_ version: String) -> [Int] {
		version
			.drop { !($0.isASCII && $0.isNumber) }
			.prefix { ($0.isASCII && $0.isNumber) || $0 == "." }
			.split(separator: ".")
			.compactMap { Int($0) }
	}
}
