//
//  SourceAppsCoordinator+Data.swift
//  PPSign
//
//  Extracted from SourceAppsTableRepresentableView.swift for maintainability.
//

import SwiftUI
import AltSourceKit
import CoreData

extension SourceAppsTableRepresentableView.Coordinator {
        // MARK: - Sorting & Filtering

        /// Builds a complete cache snapshot off-main from immutable inputs. It
        /// never touches `cache` or other main-thread state, so the caller can
        /// replace `cache` in one step back on the main thread.
        static func buildSnapshot(
            sources: [ASRepository],
            baseApps: [AppEntry],
            searchableApps: [SearchableEntry],
            rebuildBase: Bool,
            sortOption: SourceAppsView.SortOption,
            sortAscending: Bool,
            searchText: String
        ) -> CacheSnapshot {
            let allApps: [AppEntry]
            let searchable: [SearchableEntry]
            if rebuildBase || baseApps.isEmpty || searchableApps.isEmpty {
                allApps = sources.flatMap { source in
                    source.apps.map { (source: source, app: $0) }
                }
                searchable = allApps.map { entry in
                    let searchComponents = [
                        entry.app.name,
                        entry.app.description,
                        entry.app.subtitle,
                        entry.app.localizedDescription,
                        entry.app.id // bundle identifier
                    ].compactMap { $0?.lowercased() }
                    return (app: entry, searchString: searchComponents.joined(separator: " "))
                }
            } else {
                allApps = baseApps
                searchable = searchableApps
            }

            var filtered = allApps
            if !searchText.isEmpty {
                let lowercaseSearch = searchText.lowercased()
                filtered = searchable.compactMap { searchableApp in
                    searchableApp.searchString.contains(lowercaseSearch) ? searchableApp.app : nil
                }
            }

            var groupedByName: [String: [AppEntry]] = [:]
            var groupedByDate: [String: [AppEntry]] = [:]
            var sectionTitles: [String] = []
            let sorted: [AppEntry]

            switch sortOption {
            case .default:
                sorted = sortAscending ? filtered : Array(filtered.reversed())

            case .name:
                sorted = filtered.sorted { lhs, rhs in
                    let n1 = lhs.app.name ?? ""
                    let n2 = rhs.app.name ?? ""
                    let comparison = n1.localizedCaseInsensitiveCompare(n2) == .orderedAscending
                    return sortAscending ? comparison : !comparison
                }
                groupedByName = Dictionary(grouping: sorted) { entry in
                    let first = entry.app.name?.trimmingCharacters(in: .whitespacesAndNewlines).first?.uppercased() ?? "#"
                    return first.unicodeScalars.first.map { $0.value >= 65 && $0.value <= 90 } == true ? first : "#"
                }
                sectionTitles = groupedByName.keys.sorted { lhs, rhs in
                    if lhs == "#" { return false }
                    if rhs == "#" { return true }
                    return sortAscending ? lhs < rhs : lhs > rhs
                }

            case .date:
                let formatter = SourceAppsView.SortOption.sectionDateFormatter
                let grouped = Dictionary(grouping: filtered) {
                    $0.app.currentDate?.date.stripTime() ?? .distantPast
                }
                let sortedDates = grouped.keys.sorted(by: { sortAscending ? $0 > $1 : $0 < $1 })
                // Within each day, always sort newest-first regardless of sortAscending.
                groupedByDate = grouped.reduce(into: [:]) { result, pair in
                    let key = formatter.string(from: pair.key)
                    let sortedApps = pair.value.sorted { lhs, rhs in
                        let d1 = lhs.app.currentDate?.date ?? .distantPast
                        let d2 = rhs.app.currentDate?.date ?? .distantPast
                        return d1 > d2
                    }
                    result[key] = sortedApps
                }
                sectionTitles = sortedDates.map { formatter.string(from: $0) }
                sorted = sortedDates.flatMap { date -> [AppEntry] in
                    let key = formatter.string(from: date)
                    return groupedByDate[key] ?? []
                }
            }

            return CacheSnapshot(
                allApps: allApps,
                searchableApps: searchable,
                sortedApps: sorted,
                groupedByName: groupedByName,
                groupedByDate: groupedByDate,
                sectionTitles: sectionTitles
            )
        }

        /// Replaces the whole cache with a freshly built snapshot in one step.
        func apply(_ snapshot: CacheSnapshot) {
            cache = Cache(snapshot)
        }

        // MARK: - Index Path Calculation

        func calculateIndexPath(for targetIndex: Int, in allApps: [AppEntry]) -> IndexPath {
            switch sortOption {
            case .default:
                return IndexPath(row: targetIndex, section: 0)

            case .name:
                return calculateNameIndexPath(for: targetIndex, in: allApps)

            case .date:
                return calculateDateIndexPath(for: targetIndex, in: allApps)
            }
        }

        func calculateNameIndexPath(for targetIndex: Int, in allApps: [AppEntry]) -> IndexPath {
            let targetApp = allApps[targetIndex]
            let firstLetter = targetApp.app.name?.trimmingCharacters(in: .whitespacesAndNewlines).first?.uppercased() ?? "#"
            let sectionKey = firstLetter.unicodeScalars.first.map { $0.value >= 65 && $0.value <= 90 } == true ? firstLetter : "#"

            guard let sectionIndex = cache.sectionTitles.firstIndex(of: sectionKey),
                  let appsInSection = cache.groupedByName[sectionKey],
                  let rowIndex = appsInSection.firstIndex(where: {
                      $0.app.currentUniqueId == targetApp.app.currentUniqueId
                  }) else {
                return IndexPath(row: 0, section: 0)
            }

            return IndexPath(row: rowIndex, section: sectionIndex)
        }

        func calculateDateIndexPath(for targetIndex: Int, in allApps: [AppEntry]) -> IndexPath {
            let targetApp = allApps[targetIndex]
            let dateKey = SourceAppsView.SortOption.sectionDateFormatter.string(
                from: targetApp.app.currentDate?.date.stripTime() ?? .distantPast
            )

            guard let sectionIndex = cache.sectionTitles.firstIndex(of: dateKey),
                  let appsInSection = cache.groupedByDate[dateKey],
                  let rowIndex = appsInSection.firstIndex(where: {
                      $0.app.currentUniqueId == targetApp.app.currentUniqueId
                  }) else {
                return IndexPath(row: 0, section: 0)
            }

            return IndexPath(row: rowIndex, section: sectionIndex)
        }

        // MARK: - Cache Management

        // MARK: - Render Window

        /// Caches rows-per-section and running offset for the current sort, so the window applies across sections in O(1).
        func rebuildSectionMetrics() {
            let counts: [Int]
            switch sortOption {
            case .default:
                counts = [cache.sortedApps.count]
            case .name:
                counts = cache.sectionTitles.map { cache.groupedByName[$0]?.count ?? 0 }
            case .date:
                counts = cache.sectionTitles.map { cache.groupedByDate[$0]?.count ?? 0 }
            }
            cache.sectionRowCounts = counts

            var cumulative = [Int]()
            cumulative.reserveCapacity(counts.count)
            var running = 0
            for c in counts {
                cumulative.append(running)
                running += c
            }
            cache.sectionCumulative = cumulative
        }

        /// Sections currently rendered and rows in the last (possibly partial) one, given `displayLimit`.
        func visibleWindow() -> (sections: Int, lastRows: Int) {
            let counts = cache.sectionRowCounts
            guard !counts.isEmpty else { return (0, 0) }

            var cum = 0
            for (i, c) in counts.enumerated() {
                if cum + c >= displayLimit {
                    let rows = displayLimit - cum
                    return rows > 0 ? (i + 1, min(rows, c)) : (i, 0)
                }
                cum += c
            }
            return (counts.count, counts.last ?? 0)
        }

        func invalidateCache(rebuildBase: Bool = true, resetWindow: Bool = true) {
            buildGeneration &+= 1
            let generation = buildGeneration
            isBuilding = true
            cache.clearSorted()

            // Capture immutable inputs on the main thread; the background
            // builder reads nothing from the coordinator.
            let sources = self.sources
            let baseApps = rebuildBase ? [] : cache.allApps
            let searchableApps = rebuildBase ? [] : cache.searchableApps
            let sortOption = self.sortOption
            let sortAscending = self.sortAscending
            let searchText = self.searchText

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let snapshot = Self.buildSnapshot(
                    sources: sources,
                    baseApps: baseApps,
                    searchableApps: searchableApps,
                    rebuildBase: rebuildBase || baseApps.isEmpty,
                    sortOption: sortOption,
                    sortAscending: sortAscending,
                    searchText: searchText
                )

                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.buildGeneration == generation else { return }

                    self.apply(snapshot)
                    self.rebuildSectionMetrics()
                    self.isBuilding = false
                    // Reset the window to top only when the list changed; cosmetic refreshes keep scroll position.
                    if resetWindow {
                        self.displayLimit = self.pageSize
                    } else {
                        // Keep covering the current scroll position.
                        self.displayLimit = min(max(self.displayLimit, self.pageSize), max(snapshot.sortedApps.count, self.pageSize))
                    }
                    self.isGrowingWindow = false

                    if let tableView = self.uiTableView {
                        // tableView may be gone during rapid search — guard against crashes.
                        guard tableView.window != nil else {
                            self.onUIReady?()
                            return
                        }

                        UIView.transition(with: tableView, duration: 0.3, options: [.transitionCrossDissolve], animations: {
                            tableView.reloadData()
                        }) { [weak self] _ in
                            self?.onUIReady?()
                        }
                    }
                }
            }
        }

}
