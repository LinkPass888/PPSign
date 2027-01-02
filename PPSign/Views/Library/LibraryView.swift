import SwiftUI
import CoreData
import AltSourceKit
import NimbleViews
import NimbleExtensions

// MARK: - View
struct LibraryView: View {
    private let downloadManager = DownloadManager.shared
    @ObservedObject private var tabSelection = TabSelectionObserver.shared
    @ObservedObject private var _updateChecker = AppUpdateChecker.shared
    @ObservedObject private var _sources = SourcesViewModel.shared
    @AppStorage("PPSign.libraryShowsUpdates") private var _showsUpdates = true
    @State private var _updateRoute: UpdateRoute?
    @State private var _selectedRoute: SourceAppsView.SourceAppRoute?
    @State private var _isHistoryPresenting = false
    
    @State private var _selectedInfoAppPresenting: AnyApp?
    @State private var _sideloadedDetail: SideloadedDetailRoute?
    @State private var _refreshing: Set<String> = []
    @State private var _selectedSigningAppPresenting: AnyApp?
    @State private var _isDownloadingPresenting = false
    @State private var _alertDownloadString: String = "" // for _isDownloadingPresenting
    
    // MARK: Selection State
    @State private var _selectedAppUUIDs: Set<String> = []
    @State private var _editMode: EditMode = .inactive
    @State private var _batchRequest: BatchRequest?

    @State private var _searchText = ""
    @State private var _selectedScope: Scope = .all
    @AppStorage("PPSign.librarySort") private var _sortRaw = ""
    @State private var _sizes: [String: Int64] = [:]
    @State private var _installedStates: [String: InstalledAppState] = [:]
    @State private var _deviceApps: [RustEngine.SideloadedApp] = InstalledAppState.cachedDeviceApps
    @State private var _isPaired = false
    @State private var _sourceIconIndex: [String: URL] = [:]
    @State private var _sourceIconTask: Task<Void, Never>?
    @State private var _deviceAppsLoading = false

    @State private var scrollProxy: ScrollViewProxy?
    
    @Namespace private var _namespace
    
    // MARK: Fetch
    @FetchRequest(
        entity: Signed.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \Signed.sortIndex, ascending: true)],
        animation: .snappy
    ) private var _signedApps: FetchedResults<Signed>

    @FetchRequest(
        entity: Imported.entity(),
        sortDescriptors: [NSSortDescriptor(keyPath: \Imported.sortIndex, ascending: true)],
        animation: .snappy
    ) private var _importedApps: FetchedResults<Imported>
    
    // MARK: Computed Properties
    private var filteredSignedApps: [Signed] {
        _sorted(_signedApps.filter(_matches))
    }
    
    private var filteredImportedApps: [Imported] {
        _sorted(_importedApps.filter(_matches))
    }

    private var _canReorder: Bool {
        _searchText.isEmpty && _sortRaw.isEmpty
    }

    private func _matches(_ app: AppInfoPresentable) -> Bool {
        if _selectedScope == .updates, _update(for: app) == nil { return false }
        let query = _searchText.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || (app.name?.localizedCaseInsensitiveContains(query) ?? false)
    }

    private func _update(for app: AppInfoPresentable) -> AppUpdate? {
        _updateChecker.update(for: app).flatMap { $0.libraryUUID == app.uuid ? $0 : nil }
    }
    
    private var shouldShowSignedSection: Bool {
        _selectedScope != .imported
    }
    
    private var shouldShowImportedSection: Bool {
        _selectedScope != .signed
    }
    
    private var hasNoContent: Bool {
        if _hasSearchQuery {
            return filteredSignedApps.isEmpty && filteredImportedApps.isEmpty
        }
        if _selectedScope == .all {
            return filteredSignedApps.isEmpty
                && filteredImportedApps.isEmpty
                && !_showsSideloadedSection
                && !(_showsUpdates && !_updateChecker.updates.isEmpty)
        }
        return filteredSignedApps.isEmpty && filteredImportedApps.isEmpty
    }

    private var _hasSearchQuery: Bool {
        !_searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: Body
    var body: some View {
        NBNavigationView(.localized("Library")) {
            mainContent
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if _editMode.isEditing {
                            HStack(spacing: 12) {
                                Button("Done") {
                                    withAnimation {
                                        _editMode = .inactive
                                        _selectedAppUUIDs.removeAll()
                                    }
                                }
                                Button(action: selectAllApps) {
                                    Text(.localized("Select All"))
                                }
                            }
                        } else {
                            Button("Edit") {
                                withAnimation {
                                    _editMode = .active
                                }
                            }
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        if !_editMode.isEditing {
                            Menu {
                                importMenuActions
                            } label: {
                                Image(systemName: "plus")
                                    .accessibilityLabel(String.localized("Add"))
                            }
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        if !_editMode.isEditing {
                            Menu {
                                Picker(.localized("Show"), selection: $_selectedScope) {
                                    ForEach(Scope.allCases, id: \.displayName) { scope in
                                        Label(scope.displayName, systemImage: scope.systemImage).tag(scope)
                                    }
                                }
                                Section {
                                    Picker(.localized("Sort By"), selection: $_sortRaw) {
                                        Label(.localized("Manual"), systemImage: "hand.draw").tag("")
                                        Label(.localized("Updates First"), systemImage: "arrow.down.circle").tag(Self._updatesFirst)
                                        ForEach(ItemSortOption.allCases) { option in
                                            Label(option.label, systemImage: option.systemImage).tag(option.rawValue)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                }
                                Section {
                                    Toggle(isOn: $_showsUpdates) {
                                        Label(.localized("Show Updates"), systemImage: "arrow.down.circle")
                                    }
                                }
                                Section {
                                    Button(.localized("History"), systemImage: "clock") {
                                        _isHistoryPresenting = true
                                    }
                                }
                            } label: {
                                Image(systemName: "line.3.horizontal.decrease")
                                    .accessibilityLabel(String.localized("Options"))
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if _editMode.isEditing {
                        selectionActionBar
                    }
                }
                .environment(\.editMode, $_editMode)
                .navigationDestinationIfAvailable(item: $_selectedRoute) { route in
                    SourceAppsDetailView(source: route.source, app: route.app)
                }
                .sheet(item: $_updateRoute) { route in
                    NavigationStack {
                        UpdatePickerView(route: route)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button(.localized("Done")) { _updateRoute = nil }
                                        .appToolbarAction()
                                }
                            }
                    }
                }
                .sheet(isPresented: $_isHistoryPresenting) {
                    NavigationStack {
                        InstallHistoryView()
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button(.localized("Done")) { _isHistoryPresenting = false }
                                        .appToolbarAction()
                                }
                            }
                    }
                }
                .sheet(item: $_selectedInfoAppPresenting) { app in
                    LibraryInfoView(app: app.base)
                }
                .sheet(item: $_sideloadedDetail) { route in
                    NavigationStack {
                        SideloadedDetailView(
                            deviceApp: route.deviceApp,
                            localApp: route.localApp,
                            sourceIconURL: route.sourceIconURL,
                            onReSign: { app in
                                _selectedSigningAppPresenting = AnyApp(base: app)
                            },
                            onDeleteRecord: { app in
                                Storage.shared.trashApps([app])
                                _refreshInstalledStates()
                            }
                        )
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(.localized("Done")) { _sideloadedDetail = nil }
                                    .appToolbarAction()
                            }
                        }
                    }
                }
                .fullScreenCover(item: $_batchRequest, onDismiss: InstallCleanup.flush) { request in
                    BatchSignView(apps: request.apps, mode: request.mode)
                }
                .fullScreenCover(item: $_selectedSigningAppPresenting) { app in
                    SigningView(app: app.base)
                        .compatNavigationTransition(id: app.base.uuid ?? "", ns: _namespace)
                }
                .alert(.localized("Import from URL"), isPresented: $_isDownloadingPresenting) {
                    urlImportAlert
                }
                .onChange(of: _editMode) { mode in
                    if mode == .inactive {
                        _selectedAppUUIDs.removeAll()
                    }
                }
                .task(id: _sort == .sizeLargest ? _signedApps.count + _importedApps.count : -1) {
                    await _loadSizes()
                }
        }
    }
    
    // MARK: Main Content View
    @ViewBuilder
    private var mainContent: some View {
        ScrollViewReader { proxy in
            NBListAdaptable {
                if !hasNoContent {
                    appsListContent
                }
            }
            .searchable(text: $_searchText, placement: .platform())
            .compatSearchScopes($_selectedScope) {
                ForEach(Scope.allCases, id: \.displayName) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                scrollProxy = proxy
                _scheduleSourceIconIndex(_sources.sources, debounce: false)
                _refreshInstalledStates()
            }
            .onReceive(_sources.$sources) { sources in
                _scheduleSourceIconIndex(sources, debounce: true)
            }
            .onChange(of: _signedApps.count) { _ in
                _refreshInstalledStates()
            }
            .onChange(of: tabSelection.highlightedAppUUID) { newUUID in
                if let uuid = newUUID {
                    withAnimation(.easeInOut(duration: 0.5)) {
                        proxy.scrollTo(uuid, anchor: .center)
                    }
                }
            }
        }
        .overlay {
            if hasNoContent {
                emptyStateView
            }
        }
    }
    
    // MARK: Apps List Content
    @ViewBuilder
    private var appsListContent: some View {
        if _searchText.isEmpty, _selectedScope == .all, _editMode != .active,
           _showsUpdates, !_updateChecker.updates.isEmpty {
            updatesSection
        }

        if !filteredImportedApps.isEmpty, shouldShowImportedSection {
            importedAppsSection
        }

        if !filteredSignedApps.isEmpty, shouldShowSignedSection {
            signedAppsSection
        }

        if _searchText.isEmpty, _selectedScope == .all, _editMode != .active,
           _showsSideloadedSection {
            sideloadedSection
        }
    }
    
    private func _cell(for app: AppInfoPresentable) -> some View {
        LibraryCellView(
            app: app,
            selectedInfoAppPresenting: $_selectedInfoAppPresenting,
            selectedSigningAppPresenting: $_selectedSigningAppPresenting,
            selectedAppUUIDs: $_selectedAppUUIDs,
            isHighlighted: app.uuid == tabSelection.highlightedAppUUID,
            update: _showsUpdates || _selectedScope == .updates ? _update(for: app) : nil,
            onUpdate: _startUpdate,
            onSelectMore: { _beginSelection(with: app) }
        )
    }

    private func _startUpdate(_ update: AppUpdate) {
        if !_updateChecker.autoUpdate(update) {
            _updateRoute = UpdateRoute(key: update.id, sourceIDs: nil)
        }
    }

    // MARK: Updates Section

    /// Paired: the device's own sideloaded list. Not paired: local install
    /// records. Either way one row per bundle ID, newest version wins.
    /// Certificate-signed apps stay recorded for update detection but
    /// don't show in the sideloaded section.
    private var _displayDeviceApps: [RustEngine.SideloadedApp] {
        _dedupedDeviceApps.filter { _isAppleIDSigned($0) }
    }

    private var _showsSideloadedSection: Bool {
        !_displayDeviceApps.isEmpty || !_extraLocalApps.isEmpty
    }

    private var _localSideloadedApps: [Signed] {
        // SideStore keeps an InstalledApp record per app and always shows
        // it; history here is every signed record, installed or not.
        let history = _signedApps.filter { $0.identifier != nil && $0.certificate == nil }
        return Self._deduped(history) { $0.identifier ?? "" } version: {
            $0.identifier.flatMap { _installedStates[$0]?.version } ?? $0.version
        } date: { $0.date }
    }

    private var _dedupedDeviceApps: [RustEngine.SideloadedApp] {
        Self._deduped(_deviceApps) { $0.bundleID } version: { $0.version } date: { $0.profileExpiry }
            .sorted { (_isAppleIDSigned($0) ? 0 : 1) < (_isAppleIDSigned($1) ? 0 : 1) }
    }

    /// Uses the shared resolver with this view's loaded library snapshot, so
    /// the list, detail and widget never disagree about an app.
    private func _isAppleIDSigned(_ app: RustEngine.SideloadedApp) -> Bool {
        AppleIDSideloadedResolver.isAppleIDSigned(app, signedApps: Array(_signedApps))
    }

    /// One entry per bundle ID: highest version, then latest date.
    private static func _deduped<T>(
        _ items: [T],
        id: (T) -> String,
        version: (T) -> String?,
        date: (T) -> Date?
    ) -> [T] {
        var best: [String: T] = [:]
        var order: [String] = []
        for item in items {
            let key = id(item)
            guard !key.isEmpty else { continue }
            guard let current = best[key] else {
                best[key] = item
                order.append(key)
                continue
            }
            let cmp = SelfUpdateManager.compare(version(item) ?? "", version(current) ?? "")
            if cmp == .orderedDescending
                || (cmp == .orderedSame && (date(item) ?? .distantPast) > (date(current) ?? .distantPast)) {
                best[key] = item
            }
        }
        return order.compactMap { best[$0] }
    }

    private func _refreshInstalledStates() {
        var states: [String: InstalledAppState] = [:]
        // One registry snapshot + index per refresh instead of one per app.
        let bundleIndex = InstalledAppState.bundleIndex()
        for app in _signedApps {
            guard let id = app.identifier, states[id] == nil else { continue }
            // Apple ID signing installs as bundleID.teamID.
            if let installed = InstalledAppState.installedSourceApp(id, index: bundleIndex) {
                states[id] = installed.state
            }
        }
        _installedStates = states
        // Just-signed version is newer than the cached enumeration:
        // patch it now so the update banner clears without waiting
        // for the device enumeration to finish.
        var patched = false
        for app in _signedApps {
            guard let id = app.identifier, let version = app.version else { continue }
            for index in _deviceApps.indices
            where bundleIDMatches(_deviceApps[index].bundleID, id) {
                if SelfUpdateManager.compare(version, _deviceApps[index].version ?? "") == .orderedDescending {
                    _deviceApps[index] = RustEngine.SideloadedApp(
                        bundleID: _deviceApps[index].bundleID, name: _deviceApps[index].name,
                        version: version, signerIdentity: _deviceApps[index].signerIdentity,
                        profileExpiry: _deviceApps[index].profileExpiry,
                        teamID: _deviceApps[index].teamID, profileName: _deviceApps[index].profileName)
                    patched = true
                }
            }
        }
        if patched {
            InstalledAppState.cachedDeviceApps = _deviceApps
            AppUpdateChecker.shared.recompute()
        }
        _isPaired = HeartbeatManager.hasAnyPairingFile()
        if _isPaired, !_deviceAppsLoading {
            _deviceAppsLoading = true
            Task {
                await _loadDeviceApps()
                _deviceAppsLoading = false
            }
        }
    }

    private func _loadDeviceApps() async {
        // Enumeration needs the loopback reachable. Probe the device
        // address itself: a router loopback has no local tunnel
        // interface, so looking for one misses it.
        let reachable = await Task.detached(priority: .userInitiated) {
            HeartbeatManager.shared.shouldUseDirectLockdown()
                || LoopbackVPN.isConnected
        }.value
        guard reachable else { return }
        do {
            let apps = try await RustEngine.shared.sideloadedApps()
            _deviceApps = apps
            InstalledAppState.cachedDeviceApps = apps
            // Real device list: drop cached icons of apps that are gone.
            SideloadedIconCache.prune(keeping: Set(apps.map(\.bundleID)))
            AppUpdateChecker.shared.recompute()
        } catch {}
    }

    /// Paired and enumeration succeeded: device rows. Otherwise local rows.
    @ViewBuilder
    private var updatesSection: some View {
        NBSection(
            .localized("Updates Available"),
            secondary: _updateChecker.updates.count.description
        ) {
            ForEach(_updateChecker.updates) { update in
                HStack(spacing: NBSpacing.row) {
                    FRInstalledAppIconView(
                        bundleID: update.deviceBundleID ?? update.best.app.id ?? update.id,
                        localApp: _updateChecker.libraryApp(for: update),
                        sourceIconURL: update.best.app.iconURL,
                        size: 57
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        NBTitleWithSubtitleView(
                            title: update.name,
                            subtitle: "\(update.installedVersion) → \(update.best.version) · \(update.best.sourceName)",
                            linelimit: 0
                        )
                    }

                    Spacer()

                    Button {
                        NBHaptic.tap()
                        _startUpdate(update)
                    } label: {
                        Text(.localized("Update"))
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minWidth: 66, minHeight: 32)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture {
                    _selectedRoute = SourceAppsView.SourceAppRoute(
                        source: update.best.repository,
                        app: update.best.app
                    )
                }
            }
        }
    }

    // MARK: Sideloaded Section

    /// Local history rows the device enumeration didn't already cover.
    private var _extraLocalApps: [Signed] {
        let deviceIDs = Set(_dedupedDeviceApps.map(\.bundleID))
        let teams = AppleAccountStore.accounts.compactMap(\.teamID)
        return _localSideloadedApps.filter { app in
            guard let id = app.identifier else { return false }
            if deviceIDs.contains(id) { return false }
            return !teams.contains { deviceIDs.contains(id + "." + $0) }
        }
    }

    @ViewBuilder
    private var sideloadedSection: some View {
        NBSection(
            .localized("Sideloaded"),
            secondary: (_displayDeviceApps.count + _extraLocalApps.count).description
        ) {
            ForEach(_displayDeviceApps) { app in
                _deviceRow(app)
            }
            ForEach(_extraLocalApps, id: \.uuid) { app in
                HStack(spacing: NBSpacing.row) {
                    FRAppIconView(app: app, size: 57)

                    VStack(alignment: .leading, spacing: 4) {
                        NBTitleWithSubtitleView(
                            title: app.name ?? .localized("Unknown"),
                            subtitle: _sideloadedSubtitle(for: app),
                            linelimit: 0
                        )
                    }

                    Spacer()

                    if let (info, expiry) = _expiryInfo(for: app) {
                        Button {
                            if app.certificate == nil {
                                _renewLocalApp(app)
                            } else {
                                _selectedSigningAppPresenting = AnyApp(base: app)
                            }
                        } label: {
                            ExpiryCapsuleView(info: info, refreshing: app.identifier.map { _refreshing.contains($0) } ?? false, expiry: app.certificate == nil ? expiry : nil)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .onTapGesture {
                    _sideloadedDetail = SideloadedDetailRoute(deviceApp: nil, localApp: app)
                }
                .swipeActions(edge: .trailing) {
                    Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
                        // Local record only; the installed app stays.
                        Storage.shared.trashApps([app])
                        _refreshInstalledStates()
                    }
                }
            }
        }
    }

    /// Local "Signed" record matching a device bundle ID (exact or team-suffixed).
    private func _localRecord(for app: RustEngine.SideloadedApp) -> Signed? {
        _signedApps.first { $0.identifier == app.bundleID }
            ?? _signedApps.first { signed in
                guard let id = signed.identifier else { return false }
                return bundleIDMatches(app.bundleID, id)
            }
    }

    @ViewBuilder
    private func _deviceRow(_ app: RustEngine.SideloadedApp) -> some View {
        let local = _localRecord(for: app)
        HStack(spacing: NBSpacing.row) {
            FRInstalledAppIconView(
                bundleID: app.bundleID,
                localApp: local,
                sourceIconURL: _sourceIconURL(for: app.bundleID),
                size: 57,
                // Only Apple ID sideloaded apps reach this row.
                cachesIcon: true
            )

            VStack(alignment: .leading, spacing: 4) {
                NBTitleWithSubtitleView(
                    title: app.name ?? app.bundleID,
                    subtitle: "\(app.version ?? .localized("Unknown")) • \(app.bundleID)",
                    linelimit: 0
                )
            }

            Spacer()

            if let expiry = AppleIDSideloadedResolver.expiry(for: app) {
                let info = expiry.expirationInfo()
                Button {
                    _renewDeviceApp(app)
                } label: {
                    ExpiryCapsuleView(
                        info: info,
                        refreshing: _refreshing.contains(app.bundleID),
                        expiry: _isAppleIDSigned(app) ? expiry : nil
                    )
                }
                .buttonStyle(.plain)
                .disabled(_refreshing.contains(app.bundleID))
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            _sideloadedDetail = SideloadedDetailRoute(
                deviceApp: app,
                localApp: local,
                sourceIconURL: _sourceIconURL(for: app.bundleID)
            )
        }
        .contextMenu {
            Button {
                InstalledAppState.open(bundleID: app.bundleID)
            } label: {
                Label(.localized("Open"), systemImage: "arrow.up.forward.app")
            }
            if let local {
                Button {
                    _selectedSigningAppPresenting = AnyApp(base: local)
                } label: {
                    Label(.localized("Re-sign"), systemImage: "signature")
                }
            }
            Button {
                UIPasteboard.general.string = app.bundleID
            } label: {
                Label(.localized("Copy Bundle ID"), systemImage: "doc.on.doc")
            }
            if let local {
                Button(role: .destructive) {
                    // Local record only; the installed app stays.
                    Storage.shared.trashApps([local])
                    _refreshInstalledStates()
                } label: {
                    Label(.localized("Delete Local Record"), systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let local {
                Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
                    // Local record only; the installed app stays.
                    Storage.shared.trashApps([local])
                    _refreshInstalledStates()
                }
            }
        }
    }

    private static func _makeSourceIconIndex(_ sources: [AltSource: ASRepository]) -> [String: URL] {
        var index: [String: URL] = [:]
        for (_, repo) in sources {
            for app in repo.apps {
                guard let id = app.id, !id.isEmpty, let iconURL = app.iconURL else { continue }
                index[id] = iconURL
            }
        }
        return index
    }

    /// Builds the icon index off the main thread; a burst of source publishes
    /// cancels the pending build and runs one rebuild after it settles.
    private func _scheduleSourceIconIndex(_ sources: [AltSource: ASRepository], debounce: Bool) {
        _sourceIconTask?.cancel()
        _sourceIconTask = Task {
            if debounce {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            let index = await Task.detached(priority: .utility) {
                Self._makeSourceIconIndex(sources)
            }.value
            guard !Task.isCancelled else { return }
            _sourceIconIndex = index
        }
    }

    private func _sourceIconURL(for bundleID: String) -> URL? {
        var candidate = bundleID
        while true {
            if let url = _sourceIconIndex[candidate] { return url }
            guard let dot = candidate.lastIndex(of: ".") else { return nil }
            candidate = String(candidate[..<dot])
        }
    }

    private func _expiryInfo(for app: Signed) -> (Date.ExpirationInfo, Date)? {
        guard let expiry = AppleIDSideloadedResolver.expiry(for: app) else { return nil }
        return (expiry.expirationInfo(), expiry)
    }

    private func _renewDeviceApp(_ app: RustEngine.SideloadedApp) {
        _refreshing.insert(app.bundleID)
        // SideStore-style: fresh profile, no re-signing, no local copy.
        Task {
            do {
                let done = try await RustEngine.shared.refreshProfiles(bundleIDs: [app.bundleID])
                if done.isEmpty {
                    Toast.error(.localized("Apple has no App ID for this app under your account."), duration: .sticky)
                } else {
                    Toast.success(.localized("Refreshed"))
                    _refreshInstalledStates()
                }
            } catch {
                Toast.error(error.localizedDescription, duration: .sticky)
            }
            _refreshing.remove(app.bundleID)
        }
    }

    private func _renewLocalApp(_ app: Signed) {
        guard let id = app.identifier else { return }
        _refreshing.insert(id)
        let resigned = AppleIDSideloadedResolver.resignedBundleID(id)
        Task {
            do {
                let done = try await RustEngine.shared.refreshProfiles(bundleIDs: [resigned])
                if done.isEmpty {
                    Toast.error(.localized("Apple has no App ID for this app under your account."), duration: .sticky)
                } else {
                    Toast.success(.localized("Refreshed"))
                }
            } catch {
                Toast.error(error.localizedDescription, duration: .sticky)
            }
            _refreshing.remove(id)
            _refreshInstalledStates()
        }
    }

    private func _sideloadedSubtitle(for app: Signed) -> String {
        let installed = app.identifier.flatMap { _installedStates[$0]?.version }
        let version = installed ?? app.version ?? .localized("Unknown")
        if let id = app.identifier {
            return "\(version) • \(id)"
        }
        return version
    }

    // MARK: Signed Apps Section
    @ViewBuilder
    private var signedAppsSection: some View {
        let selectedSignedCount = filteredSignedApps.filter { app in
            guard let uuid = app.uuid else { return false }
            return _selectedAppUUIDs.contains(uuid)
        }.count

        let sectionTitle = _editMode.isEditing && selectedSignedCount > 0
            ? "\(selectedSignedCount) selected"
            : filteredSignedApps.count.description

        NBSection(
            .localized("Signed"),
            secondary: sectionTitle
        ) {
            ForEach(filteredSignedApps, id: \.uuid) { app in
                _cell(for: app)
                    .compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
                    .id(app.uuid)
            }
            .onMove(perform: _canReorder ? _moveSignedApps : nil)
        }
    }

    // MARK: Imported Apps Section
    @ViewBuilder
    private var importedAppsSection: some View {
        let selectedImportedCount = filteredImportedApps.filter { app in
            guard let uuid = app.uuid else { return false }
            return _selectedAppUUIDs.contains(uuid)
        }.count

        let sectionTitle = _editMode.isEditing && selectedImportedCount > 0
            ? "\(selectedImportedCount) selected"
            : filteredImportedApps.count.description

        NBSection(
            .localized("Imported"),
            secondary: sectionTitle
        ) {
            ForEach(filteredImportedApps, id: \.uuid) { app in
                _cell(for: app)
                    .compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
                    .id(app.uuid)
            }
            .onMove(perform: _canReorder ? _moveImportedApps : nil)
        }
    }

    // MARK: Empty State View
    @ViewBuilder
    private var emptyStateView: some View {
        if _hasSearchQuery {
            NBContentUnavailable(.localized("No Results"), systemImage: "magnifyingglass", description: "")
        } else if _selectedScope == .updates {
            NBContentUnavailable(
                .localized("Up to Date"),
                systemImage: "checkmark.circle",
                description: .localized("No newer version in your sources.")
            ) {}
        } else {
            _noAppsView
        }
    }

    private var _noAppsView: some View {
        NBContentUnavailable(
            .localized("No Apps"),
            systemImage: "questionmark.app.fill",
            description: .localized("Get started by importing your first IPA file.")
        ) {
            Menu {
                importMenuActions
            } label: {
                NBButton(.localized("Import"), style: .text)
            }
        }
    }
    
    // MARK: Selection Action Bar
    @ViewBuilder
    private var selectionActionBar: some View {
        let selection = selectedApps()
        let canSign = selection.contains { !$0.isSigned }
        let canInstall = !selection.isEmpty && selection.allSatisfy { $0.isSigned }

        HStack(spacing: 10) {
            if canInstall {
                _actionButton(.localized("Install"), systemImage: "square.and.arrow.down") {
                    _startBatch(.install)
                }
            } else {
                _actionButton(.localized("Sign"), systemImage: "signature", isDisabled: !canSign) {
                    _startBatch(.sign)
                }
                _actionButton(.localized("Sign & Install"), systemImage: "square.and.arrow.down.on.square", isDisabled: !canSign) {
                    _startBatch(.signAndInstall)
                }
            }

            Button(role: .destructive) {
                bulkDeleteSelectedApps()
            } label: {
                Image(systemName: "trash")
                    .accessibilityLabel(String.localized("Delete"))
                    .frame(height: 34)
            }
            .buttonStyle(.appSecondary(height: 34, cornerRadius: 10, horizontalPadding: 14, foregroundColor: .red))
            .disabled(_selectedAppUUIDs.isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .reportsBottomBarHeight()
    }

    @ViewBuilder
    private func _actionButton(
        _ title: String,
        systemImage: String,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
        }
        .buttonStyle(.appProminent(height: 34, cornerRadius: 10, horizontalPadding: 12))
        .disabled(isDisabled || _selectedAppUUIDs.isEmpty)
    }

    // MARK: Import Menu Actions
    @ViewBuilder
    private var importMenuActions: some View {
        Button(.localized("Import from Files"), systemImage: "folder") {
            DocumentPicker.open([.ipa, .tipa, .zip], multiple: true, folder: .apps) { urls in
                for url in urls {
                    downloadManager.startArchive(from: url, id: "FeatherManualDownload_\(UUID().uuidString)")
                }
            }
        }
        Button(.localized("Import from URL"), systemImage: "globe") {
            Presentation.afterDismiss { _isDownloadingPresenting = true }
        }
    }

    // MARK: URL Import Alert
    @ViewBuilder
    private var urlImportAlert: some View {
        TextField(.localized("URL"), text: $_alertDownloadString)
            .textInputAutocapitalization(.never)
        Button(.localized("Cancel"), role: .cancel) {
            _alertDownloadString = ""
        }
        Button(.localized("OK")) {
            let address = _alertDownloadString.trimmingCharacters(in: .whitespacesAndNewlines)
            _alertDownloadString = ""
            guard let url = URL(string: address), url.host != nil else {
                return Toast.error(.localized("Invalid URL"))
            }
            _ = downloadManager.startDownload(
                from: url,
                id: "FeatherManualDownload_\(UUID().uuidString)"
            )
        }
    }
}

// MARK: - Extension: Batch
extension LibraryView {
    struct BatchRequest: Identifiable {
        let id = UUID()
        let apps: [AppInfoPresentable]
        let mode: BatchJobRunner.Mode
    }

    private func selectedApps() -> [AppInfoPresentable] {
        getAllApps().filter { app in
            guard let uuid = app.uuid else { return false }
            return _selectedAppUUIDs.contains(uuid)
        }
    }

    private func _beginSelection(with app: AppInfoPresentable) {
        guard let uuid = app.uuid else { return }

        withAnimation {
            _editMode = .active
            _selectedAppUUIDs = [uuid]
        }
    }

    private func _startBatch(_ mode: BatchJobRunner.Mode) {
        let apps = selectedApps()
        guard !apps.isEmpty else { return }

        _batchRequest = BatchRequest(apps: apps, mode: mode)
        _selectedAppUUIDs.removeAll()
        _editMode = .inactive
    }
}

// MARK: - Extension: Reorder
extension LibraryView {
    private func _moveSignedApps(from source: IndexSet, to destination: Int) {
        var apps = filteredSignedApps
        apps.move(fromOffsets: source, toOffset: destination)

        for (index, app) in apps.enumerated() {
            app.sortIndex = Int32(index)
        }
        Storage.shared.saveContext()
    }

    private func _moveImportedApps(from source: IndexSet, to destination: Int) {
        var apps = filteredImportedApps
        apps.move(fromOffsets: source, toOffset: destination)

        for (index, app) in apps.enumerated() {
            app.sortIndex = Int32(index)
        }
        Storage.shared.saveContext()
    }
}

// MARK: - Extension: Bulk Delete
extension LibraryView {
    private func bulkDeleteSelectedApps() {
        Storage.shared.trashApps(selectedApps())
        _selectedAppUUIDs.removeAll()
        _editMode = .inactive
    }
    
    private func getAllApps() -> [AppInfoPresentable] {
        var allApps: [AppInfoPresentable] = []

        if shouldShowSignedSection {
            allApps.append(contentsOf: filteredSignedApps)
        }

        if shouldShowImportedSection {
            allApps.append(contentsOf: filteredImportedApps)
        }

        return allApps
    }

    private var areAllAppsSelected: Bool {
        let allApps = getAllApps()
        let allUUIDs = Set(allApps.compactMap { $0.uuid })
        return !allUUIDs.isEmpty && _selectedAppUUIDs == allUUIDs
    }

    private func selectAllApps() {
        if areAllAppsSelected {
            _selectedAppUUIDs.removeAll()
        } else {
            let allApps = getAllApps()
            _selectedAppUUIDs = Set(allApps.compactMap { $0.uuid })
        }
    }
}

// MARK: - Extension: View (Sort)
extension LibraryView {
    private struct SortableApp<T: AppInfoPresentable>: SortableItem {
        let app: T
        let sortSize: Int64
        var sortName: String { app.name ?? "" }
        var sortDate: Date { app.date ?? .distantPast }
    }

    private static let _updatesFirst = "updatesFirst"

    private var _sort: ItemSortOption? {
        ItemSortOption(rawValue: _sortRaw)
    }

    private func _sorted<T: AppInfoPresentable>(_ apps: [T]) -> [T] {
        if _sortRaw == Self._updatesFirst {
            let updatable = apps.filter { _update(for: $0) != nil }
            return updatable + apps.filter { _update(for: $0) == nil }
        }
        guard let sort = _sort else { return apps }
        return apps
            .map { SortableApp(app: $0, sortSize: $0.uuid.flatMap { _sizes[$0] } ?? 0) }
            .sorted(by: sort.comparator())
            .map(\.app)
    }

    private func _loadSizes() async {
        guard _sort == .sizeLargest else { return }

        let apps: [AppInfoPresentable] = Array(_signedApps) + Array(_importedApps)
        let missing = apps.compactMap { app -> (String, URL)? in
            guard let uuid = app.uuid, _sizes[uuid] == nil, let dir = Storage.shared.getUuidDirectory(for: app) else { return nil }
            return (uuid, dir)
        }
        guard !missing.isEmpty else { return }

        let sizes = await Task.detached(priority: .userInitiated) {
            missing.reduce(into: [String: Int64]()) { $0[$1.0] = FileManager.default.allocatedSize(at: $1.1) }
        }.value
        _sizes.merge(sizes) { $1 }
    }

    enum Scope: CaseIterable {
        case all
        case signed
        case imported
        case updates
        
        var displayName: String {
            switch self {
            case .all: return .localized("All")
            case .signed: return .localized("Signed")
            case .imported: return .localized("Imported")
            case .updates: return .localized("Updates")
            }
        }

        var systemImage: String {
            switch self {
            case .all: "square.grid.2x2"
            case .signed: "signature"
            case .imported: "square.and.arrow.down"
            case .updates: "arrow.down.circle"
            }
        }
    }
}


struct SideloadedDetailRoute: Identifiable {
    var deviceApp: RustEngine.SideloadedApp?
    var localApp: Signed?
    var sourceIconURL: URL?
    var id: String { deviceApp?.bundleID ?? localApp?.uuid ?? "" }
}

/// Shared SideStore-style self-signed expiry color/day helpers so the outer
/// capsule and the sideloaded detail sheet always agree.
enum SelfSignedExpiryStyle {
    static func roundedDays(until expiry: Date, from now: Date = Date()) -> Int? {
        let interval = expiry.timeIntervalSince(now)
        guard interval >= 86_400 else { return nil }
        return Int((interval / 86_400).rounded())
    }

    static func color(for expiry: Date, from now: Date = Date()) -> Color {
        guard let days = roundedDays(until: expiry, from: now) else {
            return Color(red: 1.0, green: 0.231, blue: 0.188)
        }
        switch days {
        case 2...3: return Color(red: 1.0, green: 0.584, blue: 0.0)
        case 4...5: return Color(red: 1.0, green: 0.8, blue: 0.0)
        case 6...: return Color(red: 0.204, green: 0.78, blue: 0.349)
        default: return Color(red: 1.0, green: 0.231, blue: 0.188)
        }
    }

    /// Adds a thin space between a digit and an adjacent CJK unit ("7 天").
    static func spacingCJKUnits(_ text: String) -> String {
        var result = ""
        let chars = Array(text)
        for (index, ch) in chars.enumerated() {
            result.append(ch)
            guard index + 1 < chars.count else { continue }
            let next = chars[index + 1]
            let digitThenCJK = ch.isNumber && _isCJK(next)
            let cjkThenDigit = _isCJK(ch) && next.isNumber
            if digitThenCJK || cjkThenDigit {
                result.append(" ")
            }
        }
        return result
    }

    private static func _isCJK(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
        }
    }
}

/// SideStore-style expiry capsule: while refreshing, a fill sweeps across the
/// capsule showing progress. Progress lives in this subview so a refresh only
/// redraws one capsule instead of the whole library list.
private struct ExpiryCapsuleView: View {
    let info: Date.ExpirationInfo
    let refreshing: Bool
    let expiry: Date?

    @State private var _progress: Double = 0

    // Reused across capsule renders instead of allocating a formatter per row.
    private static let _expiryFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        return formatter
    }()

    /// Whole days shown in the title for a positive remaining time of at least
    /// one day: the interval rounded to the nearest day, so 5d 20h reads "6 days".
    /// `nil` when there is no Apple ID expiry, or it is under a day or passed.
    private var _remainingDays: Int? {
        guard let expiry else { return nil }
        return SelfSignedExpiryStyle.roundedDays(until: expiry)
    }

    // SideStore's PillButton scale for self-signed apps, keyed on the same
    // rounded day count the title shows: 6+ green, 4-5 yellow, 2-3 orange,
    // 0-1 and expired red. Colors are SideStore's Refresh* asset values.
    private var _color: Color {
        guard let expiry else { return info.color }
        return SelfSignedExpiryStyle.color(for: expiry)
    }

    // SideStore's PillButton title: one unit — a fresh 7-day profile reads
    // "7 days" instead of truncating to 6. Days use the exact count `_color`
    // also reads, so the label and tint can never disagree; shorter or
    // expired times keep the formatter's hour/minute (or Expired) text.
    private var _title: String {
        let now = Date()
        let raw: String
        if let expiry, let days = _remainingDays {
            raw = Self._expiryFormatter.string(from: DateComponents(day: days))
                ?? Self._expiryFormatter.string(from: now, to: expiry)
                ?? info.formatted
        } else if let expiry, expiry > now {
            raw = Self._expiryFormatter.string(from: now, to: expiry) ?? info.formatted
        } else {
            raw = info.formatted
        }
        return Self._spacingCJKUnits(raw)
    }

    /// DateComponentsFormatter returns e.g. "7天" in Chinese; add a thin space
    /// between a digit and an adjacent CJK unit ("7 天"), leaving "7 days" alone.
    private static func _spacingCJKUnits(_ text: String) -> String {
        var result = ""
        let chars = Array(text)
        for (index, ch) in chars.enumerated() {
            result.append(ch)
            guard index + 1 < chars.count else { continue }
            let next = chars[index + 1]
            let digitThenCJK = ch.isNumber && Self._isCJK(next)
            let cjkThenDigit = Self._isCJK(ch) && next.isNumber
            if digitThenCJK || cjkThenDigit {
                result.append(" ")
            }
        }
        return result
    }

    private static func _isCJK(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x30FF,   // Hiragana / Katakana
             0x3400...0x4DBF,   // CJK Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xF900...0xFAFF:   // CJK Compatibility Ideographs
            return true
        default:
            return false
        }
    }

    private var _fill: Double {
        refreshing ? max(_progress, 0.08) : 1
    }

    var body: some View {
        Text(_title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minWidth: 66, minHeight: 32)
            .background {
                ZStack(alignment: .leading) {
                    Capsule().fill(_color.opacity(0.35))
                    Capsule()
                        .fill(_color.opacity(0.9))
                        .scaleEffect(x: _fill, anchor: .leading)
                }
            }
            .clipShape(Capsule())
            .animation(.easeInOut(duration: 0.4), value: _fill)
            .task(id: refreshing) {
                guard refreshing else {
                    _progress = 0
                    return
                }
                let start = Date()
                _progress = 0
                while !Task.isCancelled {
                    let elapsed = Date().timeIntervalSince(start)
                    _progress = min(0.92, 1 - exp(-elapsed / 3.5))
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
    }
}
