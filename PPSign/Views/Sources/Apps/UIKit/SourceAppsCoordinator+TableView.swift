//
//  SourceAppsCoordinator+TableView.swift
//  PPSign
//
//  Extracted from SourceAppsTableRepresentableView.swift for maintainability.
//

import SwiftUI
import AltSourceKit
import CoreData

extension SourceAppsTableRepresentableView.Coordinator {
        // MARK: - TableView DataSource
        
        func numberOfSections(in tableView: UITableView) -> Int {
            // Materialize the list + section metrics (lazy default path), then render only the windowed sections.
            _ = sortedApps
            return visibleWindow().sections
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            let window = visibleWindow()
            guard section < window.sections else { return 0 }
            // The last visible section may be partially rendered.
            if section == window.sections - 1 {
                return window.lastRows
            }
            return cache.sectionRowCounts[safe: section] ?? 0
        }
        
        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "AppCell", for: indexPath)

            cell.backgroundColor = .clear
            cell.selectionStyle = .default

            guard let entry = getEntry(at: indexPath) else {
                // Return empty cell if entry not found (prevents crashes)
                cell.contentConfiguration = nil
                return cell
            }

            cell.contentConfiguration = UIHostingConfiguration {
                SourceAppsCellView(source: entry.source, app: entry.app)
            }

            return cell
        }
        
        // MARK: - TableView Delegate
        
        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: true)
            guard let entry = getEntry(at: indexPath) else { return }
            onSelect(SourceAppsView.SourceAppRoute(source: entry.source, app: entry.app))
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            // Grow the render window as the user nears the end. Works for flat and sectioned layouts via the absolute (flattened) row.
            guard !isGrowingWindow, displayLimit < cache.sortedApps.count else { return }
            let absoluteRow = (cache.sectionCumulative[safe: indexPath.section] ?? 0) + indexPath.row
            guard absoluteRow >= displayLimit - 16 else { return }

            isGrowingWindow = true
            DispatchQueue.main.async { [weak self, weak tableView] in
                guard let self, let tableView else { return }
                defer { self.isGrowingWindow = false }
                let old = self.displayLimit
                let total = self.cache.sortedApps.count
                guard old < total else { return }
                self.displayLimit = min(old + self.pageSize, total)
                // The window can add rows and sections, so reloadData extends both layouts and preserves contentOffset.
                UIView.performWithoutAnimation {
                    tableView.reloadData()
                }
            }
        }
        
        func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
            let headerView = tableView.dequeueReusableHeaderFooterView(withIdentifier: "SectionHeader")
            let title = getSectionTitle(for: section)
            
            headerView?.contentConfiguration = UIHostingConfiguration {
                HStack {
                    Text(verbatim: title)
                    Spacer()
                }
                .font(.headline)
                .padding(.vertical, 2)
            }
            .background(Color(uiColor: .systemBackground))

            return headerView
        }
        
        func sectionIndexTitles(for tableView: UITableView) -> [String]? {
            guard sortOption == .name else { return nil }
            // Only offer letters currently rendered, so an index tap can't hit an unrendered section.
            let sections = visibleWindow().sections
            return sections > 0 ? Array(cache.sectionTitles.prefix(sections)) : nil
        }
        
        func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
            cache.sectionTitles.firstIndex(of: title) ?? 0
        }
        
        func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
            guard let entry = getEntry(at: indexPath) else { return nil }

            return UIContextMenuConfiguration(
                identifier: nil,
                previewProvider: nil
            ) { _ in
                let versionsMenu = UIMenu(
                    title: .localized("Copy Download URLs"),
                    image: UIImage(systemName: "list.bullet"),
                    children: self.contextActions(for: entry.app, with: { version in
                        UIPasteboard.general.string = (version?.downloadURL ?? entry.app.currentDownloadUrl)?.absoluteString
                    }, image: UIImage(systemName: "doc.on.clipboard"))
                )

                let downloadsMenu = UIMenu(
                    title: .localized("Previous Versions"),
                    image: UIImage(systemName: "square.and.arrow.down.on.square"),
                    children: self.contextActions(for: entry.app, with: { version in
                        DownloadManager.shared.startDownload(for: entry.app, from: SourcesViewModel.shared.sourceID(for: entry.source), version: version)
                    }, image: UIImage(systemName: "arrow.down"))
                )

                var actions: [UIMenuElement] = []

                let collections = SourceCollections.shared
                if let appID = entry.app.id,
                   let uuid = Storage.shared.getAllApps().first(where: { $0.originalIdentifier == appID || $0.identifier == appID })?.uuid {
                    actions.append(UIAction(
                        title: .localized("View in Library"),
                        image: UIImage(systemName: "square.grid.2x2")
                    ) { _ in
                        TabSelectionObserver.shared.navigateToLibraryWithHighlight(uuid: uuid)
                    })
                }
                let isFavorite = collections.isFavorite(entry.app, in: entry.source)
                actions.append(UIAction(
                    title: isFavorite ? .localized("Unfavorite") : .localized("Favorite"),
                    image: UIImage(systemName: isFavorite ? "star.slash" : "star")
                ) { _ in
                    collections.toggleFavorite(entry.app, in: entry.source)
                })

                let githubURL: URL? = {
                    if let website = entry.source.website, let repo = GitHubRepositoryRef(url: website) {
                        return repo.webURL
                    }
                    if let download = entry.app.currentDownloadUrl,
                       download.host?.lowercased() == "github.com",
                       let repo = GitHubRepositoryRef(url: download) {
                        return repo.webURL
                    }
                    return nil
                }()

                if let githubURL {
                    actions.append(UIAction(
                        title: .localized("View on GitHub"),
                        image: UIImage(systemName: "chevron.left.forwardslash.chevron.right")
                    ) { _ in
                        UIApplication.shared.open(githubURL)
                    })
                }

                if let bundleId = entry.app.id, githubURL == nil {
                    let appStoreAction = UIAction(
                        title: .localized("View on App Store"),
                        image: UIImage(systemName: "bag")
                    ) { _ in
                        AppStoreHelper.openAppStore(for: bundleId) { result in
                            if case .failure(let error) = result {
                                DispatchQueue.main.async {
                                    let alert = UIAlertController(
                                        title: .localized("App Store Error"),
                                        message: error.localizedDescription,
                                        preferredStyle: .alert
                                    )
                                    alert.addAction(UIAlertAction(title: .localized("OK"), style: .default))

                                    if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                                       let viewController = windowScene.windows.first?.rootViewController {
                                        viewController.present(alert, animated: true)
                                    }
                                }
                            }
                        }
                    }
                    actions.append(appStoreAction)
                }

                actions.append(contentsOf: [downloadsMenu, versionsMenu])

                if entry.app.id != nil {
                    if collections.isHidden(entry.app, in: entry.source) {
                        actions.append(UIAction(
                            title: .localized("Unhide"),
                            image: UIImage(systemName: "eye")
                        ) { _ in
                            collections.unhide(entry.app, in: entry.source)
                        })
                    } else {
                        let hideChildren: [UIMenuElement] = [
                            UIAction(title: .localized("In This Source"), image: UIImage(systemName: "eye.slash")) { _ in
                                if let key = collections.hide(entry.app, in: entry.source) {
                                    Toast.undo(.localized("Hid %@", arguments: entry.app.currentName), systemImage: "eye.slash", restore: {
                                        collections.setHidden([key], hidden: false)
                                    }, commit: {})
                                }
                            },
                            UIAction(title: .localized("In All Sources"), image: UIImage(systemName: "eye.slash.circle")) { _ in
                                if let key = collections.hide(entry.app, in: nil) {
                                    Toast.undo(.localized("Hid %@", arguments: entry.app.currentName), systemImage: "eye.slash", restore: {
                                        collections.setHidden([key], hidden: false)
                                    }, commit: {})
                                }
                            }
                        ]
                        actions.append(UIMenu(title: .localized("Hide App"), image: UIImage(systemName: "eye.slash"), children: hideChildren))
                    }
                }

                // Installed apps only. GitHub repository sources synthesize
                // app.id, so resolve the real bundle IDs the same way the
                // download button and update checker do.
                let installedIDs = [entry.app.id].compactMap { $0 }
                    + AppUpdateChecker.shared.realBundleIDs(for: entry.app, source: entry.source)
                if let bundleId = installedIDs.first(where: { AppUpdateChecker.shared.libraryKeys.contains($0) }) {
                    let isIgnored = SkippedUpdatesManager.shared.isIgnored(bundleId)
                    let ignoreAction = UIAction(
                        title: isIgnored ? .localized("Resume Updates") : .localized("Ignore Updates"),
                        image: UIImage(systemName: isIgnored ? "bell" : "bell.slash")
                    ) { _ in
                        SkippedUpdatesManager.shared.toggle(bundleId)
                    }
                    actions.append(ignoreAction)
                }

                return UIMenu(children: actions)
            }
        }
        
        // MARK: - Helper Methods
        
        func getEntry(at indexPath: IndexPath) -> (source: ASRepository, app: ASRepository.App)? {
            switch sortOption {
            case .default:
                return sortedApps[safe: indexPath.row]
            case .name:
                guard let sectionKey = cache.sectionTitles[safe: indexPath.section] else { return nil }
                return cache.groupedByName[sectionKey]?[safe: indexPath.row]
            case .date:
                guard let sectionKey = cache.sectionTitles[safe: indexPath.section] else { return nil }
                return cache.groupedByDate[sectionKey]?[safe: indexPath.row]
            }
        }
        
        func getSectionTitle(for section: Int) -> String {
            switch sortOption {
            case .default:
                return .localized("%lld Apps", arguments: sortedApps.count)
            case .name, .date: 
                return cache.sectionTitles[safe: section] ?? ""
            }
        }
        
        func contextActions(
            for app: ASRepository.App,
            with action: @escaping (ASRepository.App.Version?) -> Void,
            image: UIImage?
        ) -> [UIAction] {
            if let versions = app.versions, !versions.isEmpty {
                return versions.map { version in
                    UIAction(
                        title: version.version,
                        image: image
                    ) { _ in
                        action(version)
                    }
                }
            } else {
                return [
                    UIAction(
                        title: app.currentVersion ?? "",
                        image: image
                    ) { _ in
                        action(nil)
                    }
                ]
            }
        }
}
