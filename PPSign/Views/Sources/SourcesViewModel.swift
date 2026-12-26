//
//  SourcesViewModel.swift
//  PPSign
//
//  Created by samara on 30.04.2025.
//

import Foundation
import AltSourceKit
import SwiftUI
import NimbleJSON
import OSLog

// MARK: - Class
final class SourcesViewModel: ObservableObject {
	static let shared = SourcesViewModel()

	typealias RepositoryDataHandler = Result<ASRepository, Error>

	private let _dataService = NBFetchService()

	/// `true` when no load is in progress (idle).
	@Published var isFinished = true
	@Published var sources: [AltSource: ASRepository] = [:]

	/// The single in-flight load. All loads are serialized through this.
	private var currentFetchTask: Task<Void, Never>?
	/// Source URLs of the last completed load; skips re-fetching an identical set.
	private var lastLoadedKey: Set<String>?
	private var backgroundTaskManager: BackgroundTaskManager?

	private func key(for sources: [AltSource]) -> Set<String> {
		Set(sources.compactMap { $0.sourceURL?.absoluteString })
	}

	@MainActor
	func sourceID(for repository: ASRepository) -> String? {
		// Lists with hidden or favorite apps pass on filtered copies
		sources.first { $0.value.id == repository.id && $0.value.name == repository.name }?.key.identifier
	}

	@MainActor
	func reload(_ changed: [AltSource]) async {
		for url in changed.compactMap(\.sourceURL) {
			SourceCache.remove(for: url)
		}
		await refreshStale(Storage.shared.getSources())
	}

	@MainActor
	func refreshStale(_ sources: [AltSource]) async {
		if currentFetchTask == nil {
			lastLoadedKey = nil
		}
		await fetchSources(sources)
	}

	/// Loads every source's repository. Concurrent calls are serialized and coalesced.
	@MainActor
	func fetchSources(_ sources: FetchedResults<AltSource>, refresh: Bool = false, batchSize: Int = 4) async {
		await fetchSources(Array(sources), refresh: refresh, batchSize: batchSize)
	}

	@MainActor
	func fetchSources(_ sourcesArray: [AltSource], refresh: Bool = false, batchSize: Int = 4) async {
		let newKey = key(for: sourcesArray)

		// Coalesce: wait out any in-flight load. The task self-clears in its own
		// defer so awaiters exit instead of busy-spinning the main actor (0x8BADF00D).
		while let running = currentFetchTask {
			await running.value
		}

		// Same source set already loaded — skip (pull-to-refresh bypasses this).
		if !refresh, newKey == lastLoadedKey {
			return
		}

		let task = Task {
			defer { self.currentFetchTask = nil }
			await self._performFetch(sourcesArray, key: newKey, force: refresh, batchSize: batchSize)
		}
		currentFetchTask = task
		await task.value
	}

	@MainActor
	private func _performFetch(_ sourcesArray: [AltSource], key: Set<String>, force: Bool, batchSize: Int) async {
		isFinished = false

		if backgroundTaskManager == nil {
			backgroundTaskManager = BackgroundTaskManager(
				taskName: "SourcesViewModel",
				expirationTitle: .localized("Loading repositories"),
				expirationBody: .localized("Repository loading will continue when you reopen the app")
			)
			backgroundTaskManager?.start()
		}

		defer {
			lastLoadedKey = key
			isFinished = true
			backgroundTaskManager?.stop()
			backgroundTaskManager = nil
		}

		// Read CoreData (AltSource) fields on the main actor — it's not thread-safe.
		struct FetchItem {
			let source: AltSource
			let url: URL
			let headers: [String: String]
			var cachedAt: Date?
		}

		var items: [FetchItem] = sourcesArray.compactMap { source in
			guard let url = source.sourceURL else {
				Logger.misc.error("Source has no URL: \(source.name ?? "Unknown", privacy: .public)")
				return nil
			}
			return FetchItem(
				source: source,
				url: url,
				headers: UserAgentSettings.headers(forSource: source.identifier)
			)
		}

		Logger.misc.info("fetchSources START: \(items.count, privacy: .public) sources")

		let service = _dataService
		// Publish into a working copy cumulatively so `sources` is never blanked mid-load.
		var working: [AltSource: ASRepository] = [:]

		let cacheEnabled = SourceCache.isEnabled

		for item in items {
			working[item.source] = sources[item.source]
		}
		// Drop repos for sources that were removed since the last load.
		let validSources = Set(items.map(\.source))
		if sources.keys.contains(where: { !validSources.contains($0) }) {
			sources = sources.filter { validSources.contains($0.key) }
		}

		// Assign `sources` only when a batch actually brought new data, once per
		// batch instead of rebuilding the published dictionary unconditionally.
		func publish(_ updates: [(AltSource, ASRepository)]) {
			var copy = self.sources
			var changed = false
			for (source, repo) in updates where copy[source] != repo {
				copy[source] = repo
				changed = true
			}
			for (source, repo) in updates {
				working[source] = repo
			}
			if changed { self.sources = copy }
		}

		if cacheEnabled {
			// Check mtimes first: only fresh cache entries are decoded, stale ones
			// go straight to the network without parsing their old JSON.
			var freshIndices: [Int] = []
			var staleIndices: [Int] = []
			for (index, item) in items.enumerated() {
				let date = SourceCache.modificationDate(for: item.url)
				items[index].cachedAt = date
				if !force, let date, !SourceCache.isStale(date) {
					freshIndices.append(index)
				} else {
					staleIndices.append(index)
				}
			}

			if !freshIndices.isEmpty {
				let decoded: [(Int, Date, ASRepository)] = await withTaskGroup(of: (Int, Date, ASRepository)?.self) { group in
					for index in freshIndices {
						let url = items[index].url
						let date = items[index].cachedAt ?? Date.distantPast
						group.addTask(priority: .userInitiated) {
							guard
								let hit = SourceCache.data(for: url),
								let repo = try? JSONDecoder().decode(ASRepository.self, from: hit.data)
							else {
								return nil
							}
							return (index, date, repo)
						}
					}

					var results: [(Int, Date, ASRepository)] = []
					for await hit in group {
						if let hit { results.append(hit) }
					}
					return results
				}

				var updates: [(AltSource, ASRepository)] = []
				for (index, _, repo) in decoded {
					let source = items[index].source
					if working[source] == nil {
						working[source] = repo
						updates.append((source, repo))
					}
				}
				publish(updates)
			}

			items = staleIndices.map { items[$0] }
		}

		// Child tasks touch only Sendable values, never the NSManagedObject.
		func fetchItem(_ item: FetchItem, _ index: Int) async -> (Int, ASRepository?) {
			let url = item.url
			let headers = item.headers
			let cacheURL = cacheEnabled ? url : nil
			if let github = GitHubRepositoryRef(url: url) {
				do {
					let (repo, data) = try await GitHubSource.fetchRepository(github)
					if let cacheURL { SourceCache.store(data, for: cacheURL) }
					return (index, repo)
				} catch {
					Logger.misc.error("GitHub source fetch FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
					return (index, nil)
				}
			}
			let repo: ASRepository? = await withCheckedContinuation { continuation in
				service.fetch(from: url, headers: headers, onData: { data in
					if let cacheURL { SourceCache.store(data, for: cacheURL) }
				}) { (result: RepositoryDataHandler) in
					switch result {
					case .success(let repo):
						continuation.resume(returning: repo)
					case .failure(let error):
						Logger.misc.error("Source fetch FAILED \(url.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
						continuation.resume(returning: nil)
					}
				}
			}
			return (index, repo)
		}

		// Bounded sliding window: at most `limit` requests in flight; a finished
		// one immediately lets the next start instead of waiting for its batch.
		let limit = max(1, batchSize)
		let total = items.count
		await withTaskGroup(of: (Int, ASRepository?).self) { group in
			var nextIndex = 0
			while nextIndex < min(limit, total) {
				let index = nextIndex
				nextIndex += 1
				let item = items[index]
				group.addTask { await fetchItem(item, index) }
			}
			var pending: [(AltSource, ASRepository)] = []
			while let (index, repo) = await group.next() {
				if let repo {
					let source = items[index].source
					pending.append((source, repo))
				}
				if nextIndex < total {
					let index = nextIndex
					nextIndex += 1
					let item = items[index]
					group.addTask { await fetchItem(item, index) }
				}
				if pending.count >= limit {
					let updates = pending
					pending.removeAll(keepingCapacity: true)
					await MainActor.run { publish(updates) }
				}
			}
			if !pending.isEmpty {
				let updates = pending
				await MainActor.run { publish(updates) }
			}
		}

		Logger.misc.info("fetchSources DONE: \(working.count, privacy: .public)/\(items.count, privacy: .public) loaded")
	}
}
