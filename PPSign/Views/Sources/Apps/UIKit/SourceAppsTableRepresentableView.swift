import SwiftUI
import AltSourceKit
import CoreData
import UIKit

// MARK: - Representable
struct SourceAppsTableRepresentableView: UIViewRepresentable {
    let sources: [ASRepository]
    let sourcesVersion: Int
    let sourceErrorMessage: String?
    @Binding var searchText: String
    @Binding var sortOption: SourceAppsView.SortOption
    @Binding var sortAscending: Bool
    @Binding var scrollToAppId: String?
    let onSelect: (SourceAppsView.SourceAppRoute) -> Void
    let onUIReady: (() -> Void)?
    let onRefresh: (() async -> Void)?
    let onReload: (() -> Void)?
    
    func makeUIView(context: Context) -> UITableView {
        let tableView = HeaderSizingTableView(frame: .zero, style: .plain)
        configureTableView(tableView, context: context)
        let coordinator = context.coordinator
        coordinator.searchTextBinding = $searchText
        coordinator.searchBar.text = searchText
        coordinator.updateHeader(in: tableView, news: _news, width: tableView.bounds.width)
        tableView.onWidthChange = { [weak tableView, weak coordinator] width in
            guard let tableView, let coordinator else { return }
            coordinator.updateHeader(
                in: tableView,
                news: SourceAppsTableRepresentableView.news(from: coordinator.sources),
                width: width
            )
        }
        setupRefreshControl(tableView, context: context)
        animateTableView(tableView, context: context)
        return tableView
    }
    
    func configureTableView(_ tableView: UITableView, context: Context) {
        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "AppCell")
        tableView.register(UITableViewHeaderFooterView.self, forHeaderFooterViewReuseIdentifier: "SectionHeader")

        tableView.isPrefetchingEnabled = false
        tableView.estimatedRowHeight = 80
        tableView.rowHeight = UITableView.automaticDimension
        tableView.keyboardDismissMode = .onDrag

        tableView.contentInsetAdjustmentBehavior = .automatic

    }
    
    private var _news: [ASRepository.News] {
        Self.news(from: sources)
    }

    static func news(from sources: [ASRepository]) -> [ASRepository.News] {
        if sources.count == 1 { return sources[0].news ?? [] }
        guard UserDefaults.standard.object(forKey: "PPSign.sourcesCombinedNews") as? Bool ?? true else { return [] }

        var seen = Set<String>()
        let all = sources.flatMap { $0.news ?? [] }.filter { seen.insert($0.id).inserted }
        let newest = all.sorted { ($0.date?.date ?? .distantPast) > ($1.date?.date ?? .distantPast) }.prefix(15)
        return newest.reversed()
    }
    
    func setupRefreshControl(_ tableView: UITableView, context: Context) {
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(
            context.coordinator,
            action: #selector(Coordinator.handleRefresh(_:)),
            for: .valueChanged
        )
        tableView.refreshControl = refreshControl
        context.coordinator.refreshControl = refreshControl
    }
    
    func animateTableView(_ tableView: UITableView, context: Context) {
        tableView.alpha = 0
        
        UIView.transition(with: tableView, duration: 0.5, options: [.transitionCrossDissolve], animations: {
            tableView.alpha = 1
        }, completion: { _ in
            context.coordinator.onUIReady?()
        })
    }
    
    func updateUIView(_ tableView: UITableView, context: Context) {
        let coordinator = context.coordinator
        coordinator.uiTableView = tableView
        coordinator.onUIReady = onUIReady
        coordinator.onRefresh = onRefresh
        coordinator.onReload = onReload
        coordinator.searchTextBinding = $searchText

        if coordinator.searchBar.text != searchText {
            coordinator.searchBar.text = searchText
        }

        let changes = detectChanges(coordinator: coordinator)
        let errorChanged = coordinator.sourceErrorMessage != sourceErrorMessage
        coordinator.sources = sources
        coordinator.sourcesVersion = sourcesVersion
        coordinator.sourceErrorMessage = sourceErrorMessage

        if changes.sourcesChanged || errorChanged {
            coordinator.updateHeader(in: tableView, news: _news, width: tableView.bounds.width)
        }

        if changes.searchChanged {
            coordinator.updateSearchText(searchText)
        }

        coordinator.sortOption = sortOption
        coordinator.sortAscending = sortAscending

        if changes.needsReload {
            // Rebuild the heavy base cache only when repositories change; tab/sort/
            // search/filter reuse it. Reset the render window only when the list
            // changed, so cosmetic refreshes keep scroll position.
            coordinator.invalidateCache(
                rebuildBase: changes.sourcesChanged,
                resetWindow: changes.listChanged || changes.searchChanged
            )
        } else if !changes.hasChanges {
            DispatchQueue.main.async {
                coordinator.onUIReady?()
            }
        }

        if let scrollId = scrollToAppId {
            coordinator.scrollToApp(withId: scrollId)
            coordinator.lastScrollToAppId = scrollId

            DispatchQueue.main.async {
                self.scrollToAppId = nil
            }
        }
    }
    
    func detectChanges(coordinator: Coordinator) -> (hasChanges: Bool, searchChanged: Bool, needsReload: Bool, sourcesChanged: Bool, listChanged: Bool) {
        // O(1) version check — avoids deep-comparing [ASRepository] value structs (O(N) main-thread stall on 100k+ apps).
        let sourcesChanged = coordinator.sourcesVersion != sourcesVersion
        let searchChanged = coordinator.searchText != searchText
        let sortOptionChanged = coordinator.sortOption != sortOption
        let sortDirectionChanged = coordinator.sortAscending != sortAscending
        let needsReload = sourcesChanged || sortOptionChanged || sortDirectionChanged
        let hasChanges = needsReload || searchChanged

        return (hasChanges, searchChanged, needsReload, sourcesChanged, needsReload)
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(
            sources: sources,
            sourcesVersion: sourcesVersion,
            sourceErrorMessage: sourceErrorMessage,
            searchText: searchText,
            sortOption: sortOption,
            sortAscending: sortAscending,
            onSelect: onSelect,
            onRefresh: onRefresh,
            onReload: onReload
        )
    }
}

// MARK: - Representable Extension: Coordinator
extension SourceAppsTableRepresentableView {
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var sources: [ASRepository]
        var sourcesVersion: Int = 0
        var sourceErrorMessage: String?
        var searchText: String
        var sortOption: SourceAppsView.SortOption
        var sortAscending: Bool
        let onSelect: (SourceAppsView.SourceAppRoute) -> Void
        var onUIReady: (() -> Void)?
        var onRefresh: (() async -> Void)?
        var onReload: (() -> Void)?
        var refreshControl: UIRefreshControl?

        let searchBar = UISearchBar.makeSourceSearchBar()
        let searchDelegate = SourceSearchBarDelegate()
        var searchTextBinding: Binding<String>?
        private var headerContainer: UIView?
        private var errorBannerView: SourceErrorBannerView?
        private var newsHost: UIHostingController<SourceNewsView>?
        private var headerWidth: CGFloat = 0
        private var headerHeight: CGFloat = 0

        var lastScrollToAppId: String?
        weak var uiTableView: UITableView?
        
        typealias AppEntry = (source: ASRepository, app: ASRepository.App)
        typealias SearchableEntry = (app: AppEntry, searchString: String)

        /// Immutable result of an off-main build; swapped into `cache` on main.
        struct CacheSnapshot {
            var allApps: [AppEntry] = []
            var searchableApps: [SearchableEntry] = []
            var sortedApps: [AppEntry] = []
            var groupedByName: [String: [AppEntry]] = [:]
            var groupedByDate: [String: [AppEntry]] = [:]
            var sectionTitles: [String] = []
        }

        struct Cache {
            var allApps: [AppEntry] = []
            var sortedApps: [AppEntry] = []
            var searchableApps: [SearchableEntry] = []
            var groupedByName: [String: [AppEntry]] = [:]
            var groupedByDate: [String: [AppEntry]] = [:]
            var sectionTitles: [String] = []
            // Rows per section + running offset before each; drives the cross-section render window.
            var sectionRowCounts: [Int] = []
            var sectionCumulative: [Int] = []

            init() {}

            init(_ snapshot: CacheSnapshot) {
                allApps = snapshot.allApps
                searchableApps = snapshot.searchableApps
                sortedApps = snapshot.sortedApps
                groupedByName = snapshot.groupedByName
                groupedByDate = snapshot.groupedByDate
                sectionTitles = snapshot.sectionTitles
            }

            /// Clears the heavy base arrays; rebuild only when repositories change.
            mutating func clearBase() {
                allApps = []
                searchableApps = []
            }

            mutating func clearSorted() {
                sortedApps = []
                groupedByName = [:]
                groupedByDate = [:]
                sectionTitles = []
                sectionRowCounts = []
                sectionCumulative = []
            }
        }
        
        var cache = Cache()
        var highlightState = HighlightState()
        var searchWorkItem: DispatchWorkItem?
        // Bumped on every cache build; older off-main results are dropped on main.
        var buildGeneration = 0
        // True while the cache rebuilds off-main. Stops duplicate builds and keeps
        // `numberOfSections` from forcing a synchronous build on first mount (~1s freeze).
        var isBuilding = false

        // Incremental render window for the flat (.default) list: render a page,
        // grow on scroll — keeps reloadData/tab-switches cheap on huge sources.
        // Sectioned (.name/.date) lists stay fully rendered.
        let pageSize = 200
        var displayLimit = 200
        var isGrowingWindow = false
        
        struct HighlightState {
            var currentCell: UITableViewCell?
            var currentIndexPath: IndexPath?
            var timer: Timer?
            var isScrolling = false
            
            mutating func clear() {
                timer?.invalidate()
                timer = nil
                
                if let cell = currentCell {
                    UIView.animate(withDuration: 0.2) {
                        cell.backgroundColor = .clear
                    }
                }
                
                currentCell = nil
                currentIndexPath = nil
            }
        }
        
        // MARK: - Initialization
        
        init(
            sources: [ASRepository],
            sourcesVersion: Int,
            sourceErrorMessage: String?,
            searchText: String,
            sortOption: SourceAppsView.SortOption,
            sortAscending: Bool,
            onSelect: @escaping (SourceAppsView.SourceAppRoute) -> Void,
            onRefresh: (() async -> Void)? = nil,
            onReload: (() -> Void)? = nil
        ) {
            self.sources = sources
            self.searchText = searchText
            self.sortOption = sortOption
            self.sortAscending = sortAscending
            self.onSelect = onSelect
            self.onRefresh = onRefresh
            self.onReload = onReload
            self.sourcesVersion = sourcesVersion
            self.sourceErrorMessage = sourceErrorMessage
            super.init()

            searchBar.delegate = searchDelegate
            searchDelegate.onTextChange = { [weak self] newText in
                guard let self, self.searchTextBinding?.wrappedValue != newText else { return }
                self.searchTextBinding?.wrappedValue = newText
            }

            if sortOption != .default {
                invalidateCache()
            }
        }
        
        @objc func handleRefresh(_ refreshControl: UIRefreshControl) {
            Task { @MainActor in
                // Keep the refresh control pinned to the top during refresh.
                if let tableView = self.uiTableView {
                    tableView.setContentOffset(CGPoint(x: 0, y: tableView.contentOffset.y), animated: false)
                }

                if let onRefresh = self.onRefresh {
                    await onRefresh()
                }
                self.onReload?()

                await Task.yield()
                refreshControl.endRefreshing()
            }
        }

        // MARK: - Table Header (Search Bar + News)

        /// Builds/updates the table header: the error banner on top (when the
        /// source failed), the search bar below it, and the news strip last.
        func updateHeader(in tableView: UITableView, news: [ASRepository.News], width: CGFloat) {
            guard width > 0 else { return }

            let searchHeight = self.searchHeight(for: width)
            let hasNews = !news.isEmpty
            let newsHeight: CGFloat = hasNews ? 161 : 0
            let trimmedError = sourceErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bannerMessage = (trimmedError?.isEmpty == false) ? trimmedError : nil
            let bannerHeight = bannerMessage.map { SourceErrorBannerView.height(for: $0, width: width) } ?? 0

            let container: UIView
            if let existing = headerContainer {
                container = existing
            } else {
                container = UIView()
                container.backgroundColor = .clear
                container.addSubview(searchBar)
                headerContainer = container
            }

            if let bannerMessage {
                let banner: SourceErrorBannerView
                if let existing = errorBannerView {
                    banner = existing
                } else {
                    banner = SourceErrorBannerView(frame: .zero)
                    container.addSubview(banner)
                    errorBannerView = banner
                }
                banner.configure(message: bannerMessage)
                banner.frame = CGRect(x: 0, y: 0, width: width, height: bannerHeight)
            } else if let banner = errorBannerView {
                banner.removeFromSuperview()
                errorBannerView = nil
            }

            searchBar.frame = CGRect(x: 0, y: bannerHeight, width: width, height: searchHeight)

            if hasNews {
                let host: UIHostingController<SourceNewsView>
                if let existingHost = newsHost {
                    host = existingHost
                    host.rootView = SourceNewsView(news: news)
                } else {
                    host = UIHostingController(rootView: SourceNewsView(news: news))
                    host.view.backgroundColor = .clear
                    host.view.autoresizingMask = [.flexibleWidth]
                    container.addSubview(host.view)
                    newsHost = host
                }
                host.view.frame = CGRect(x: 0, y: bannerHeight + searchHeight, width: width, height: newsHeight)
            } else if let host = newsHost {
                host.view.removeFromSuperview()
                newsHost = nil
            }

            let height = bannerHeight + searchHeight + newsHeight
            container.frame = CGRect(x: 0, y: 0, width: width, height: height)

            if tableView.tableHeaderView !== container || abs(headerHeight - height) > 0.5 || abs(headerWidth - width) > 0.5 {
                tableView.tableHeaderView = container
            }
            headerWidth = width
            headerHeight = height
        }

        private func searchHeight(for width: CGFloat) -> CGFloat {
            let fitted = searchBar.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            return max(44, fitted.rounded(.up))
        }
        
        // MARK: - Computed Properties
        
        var sortedApps: [AppEntry] {
            // Never build synchronously on main — the flatten+sort over 100k+ apps is
            // the tab-open freeze. If cold, schedule off-main and return what we have;
            // the build reloads the table when it lands.
            if cache.sortedApps.isEmpty {
                scheduleSortedAppsBuild()
            }
            return cache.sortedApps
        }

        /// Builds the sorted/base cache off-main, then reloads on main. No-op if already building or empty.
        func scheduleSortedAppsBuild() {
            guard !isBuilding, !sources.isEmpty else { return }
            isBuilding = true
            buildGeneration &+= 1
            let generation = buildGeneration

            let sources = self.sources
            let baseApps = cache.allApps
            let searchableApps = cache.searchableApps
            let sortOption = self.sortOption
            let sortAscending = self.sortAscending
            let searchText = self.searchText

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let snapshot = Self.buildSnapshot(
                    sources: sources,
                    baseApps: baseApps,
                    searchableApps: searchableApps,
                    rebuildBase: true,
                    sortOption: sortOption,
                    sortAscending: sortAscending,
                    searchText: searchText
                )

                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.buildGeneration == generation else { return }
                    self.apply(snapshot)
                    self.rebuildSectionMetrics()
                    self.isBuilding = false

                    guard let tableView = self.uiTableView, tableView.window != nil else {
                        self.onUIReady?()
                        return
                    }
                    tableView.reloadData()
                    self.onUIReady?()
                }
            }
        }
        
        // MARK: - Search Handling

        func updateSearchText(_ newSearchText: String) {
            searchWorkItem?.cancel()
            searchWorkItem = nil

            if newSearchText.isEmpty {
                self.searchText = newSearchText
                invalidateCache(rebuildBase: false)
                return
            }

            var workItem: DispatchWorkItem?
            workItem = DispatchWorkItem { [weak self] in
                // A cancelled debounce item still runs; skip the work entirely.
                guard workItem?.isCancelled == false else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, workItem?.isCancelled == false else { return }
                    self.searchText = newSearchText
                    self.invalidateCache(rebuildBase: false)
                }
            }

            searchWorkItem = workItem
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.2, execute: workItem!)
        }
        
        // MARK: - Scrolling & Highlighting
        
        func scrollToApp(withId appId: String) {
            guard let tableView = uiTableView, !highlightState.isScrolling else { return }
            
            highlightState.isScrolling = true
            highlightState.clear()
            
            let allApps = sortedApps
            
            guard let targetIndex = allApps.firstIndex(where: { $0.app.currentUniqueId == appId }) else {
                highlightState.isScrolling = false
                retryScrollAfterDelay(appId: appId)
                return
            }
            
            let indexPath = calculateIndexPath(for: targetIndex, in: allApps)

            // Grow the window to the target row before scrolling — targetIndex is the flattened position displayLimit measures.
            if targetIndex >= displayLimit {
                displayLimit = min(targetIndex + pageSize, allApps.count)
            }

            tableView.reloadData()
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.performScroll(to: indexPath, in: tableView)
            }
        }
        
        func retryScrollAfterDelay(appId: String) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                if self.sortedApps.firstIndex(where: { $0.app.currentUniqueId == appId }) != nil {
                    self.scrollToApp(withId: appId)
                } else {
                    AppNavigationManager.shared.clearPendingNavigation()
                }
            }
        }
        
        func performScroll(to indexPath: IndexPath, in tableView: UITableView) {
            guard tableView.numberOfSections > indexPath.section,
                  tableView.numberOfRows(inSection: indexPath.section) > indexPath.row else {
                highlightState.isScrolling = false
                AppNavigationManager.shared.clearPendingNavigation()
                return
            }
            
            tableView.scrollToRow(at: indexPath, at: .middle, animated: true)
            highlightState.currentIndexPath = indexPath
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.highlightCell(at: indexPath)
                self?.highlightState.isScrolling = false
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    AppNavigationManager.shared.navigationCompletedSuccessfully()
                }
            }
        }
        
        func highlightCell(at indexPath: IndexPath) {
            guard let tableView = uiTableView,
                  let cell = tableView.cellForRow(at: indexPath) else { return }
            
            highlightState.clear()
            highlightState.currentIndexPath = indexPath
            highlightState.currentCell = cell
            
            UIView.animate(withDuration: 0.3, animations: {
                cell.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.3)
            }) { [weak self] _ in
                self?.highlightState.timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
                    self?.highlightState.clear()
                }
            }
        }
        
    }
}

// MARK: - Width Observing Table
/// UITableView doesn't re-measure `tableHeaderView` when its own width changes (rotation, first layout).
/// Report width changes so the header (search bar + news strip) can be resized to match.
private final class HeaderSizingTableView: UITableView {
    var onWidthChange: ((CGFloat) -> Void)?
    private var lastLaidOutWidth: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0, abs(width - lastLaidOutWidth) > 0.5 else { return }
        lastLaidOutWidth = width
        onWidthChange?(width)
    }
}

// MARK: - Source Error Banner
/// Slim banner at the top of the table header, above the search bar, so a
/// refresh failure never covers the search field.
private final class SourceErrorBannerView: UIView {
    private static let horizontalPadding: CGFloat = 16
    private static let verticalPadding: CGFloat = 10
    private static let iconWidth: CGFloat = 16
    private static let iconSpacing: CGFloat = 8

    private let iconView = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill"))
    private let messageLabel = UILabel()
    private let divider = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground

        iconView.tintColor = .systemOrange
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = .preferredFont(forTextStyle: .footnote)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.textColor = .label
        messageLabel.numberOfLines = 3
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        divider.backgroundColor = .separator
        divider.translatesAutoresizingMaskIntoConstraints = true

        addSubview(iconView)
        addSubview(messageLabel)
        addSubview(divider)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalPadding + 1),
            iconView.widthAnchor.constraint(equalToConstant: Self.iconWidth),
            iconView.heightAnchor.constraint(equalToConstant: Self.iconWidth),
            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: Self.iconSpacing),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding),
            messageLabel.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalPadding),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalPadding),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let hairline = 1 / max(traitCollection.displayScale, 1)
        divider.frame = CGRect(x: 0, y: bounds.height - hairline, width: bounds.width, height: hairline)
    }

    func configure(message: String) {
        messageLabel.text = message
    }

    static func height(for message: String, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        let labelWidth = max(width - Self.horizontalPadding * 2 - Self.iconWidth - Self.iconSpacing, 1)
        let bounding = (message as NSString).boundingRect(
            with: CGSize(width: labelWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        let textHeight = min(ceil(bounding.height), ceil(font.lineHeight * 3))
        return max(textHeight, ceil(font.lineHeight)) + Self.verticalPadding * 2
    }
}
