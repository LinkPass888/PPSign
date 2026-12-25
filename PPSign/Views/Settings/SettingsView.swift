//
//  SettingsView.swift
//  PPSign
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import CoreData
import NimbleViews
import UIKit
import Darwin

// MARK: - View
struct SettingsView: View {
    @AppStorage(Storage.selectedCertificateKey) private var _storedSelectedCert: String = ""
    @ObservedObject private var _selfUpdate = SelfUpdateManager.shared
    @ObservedObject private var _tabSelection = TabSelectionObserver.shared
    @Environment(\.horizontalSizeClass) private var _sizeClass

    // MARK: Fetch
    @FetchRequest(
        entity: CertificatePair.entity(),
        sortDescriptors: CertificatePair.sortDescriptors,
        animation: .snappy
    ) private var _certificates: FetchedResults<CertificatePair>

    private var selectedCertificate: CertificatePair? {
        _certificates.selected(_storedSelectedCert)
    }


    @State private var _search = ""
    @State private var _route: SettingsRoute? = SettingsRoute(page: .about)
    @State private var _path: [SettingsRoute] = []

    private var _pageMatches: [SettingsPage] {
        SettingsPage.allCases.filter { $0.title.localizedCaseInsensitiveContains(_search) }
    }

    private var _settingMatches: [(page: SettingsPage, title: String)] {
        SettingsPage.allCases.flatMap { page in
            page.settings
                .filter { $0.localizedCaseInsensitiveContains(_search) }
                .map { (page, $0) }
        }
    }
    
    // MARK: Body
    var body: some View {
        Group {
            if _sizeClass == .regular {
                NavigationSplitView {
                    _list
                        .navigationTitle(.localized("Settings"))
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 420)
                } detail: {
                    NavigationStack {
                        if let route = _route { _destination(route) }
                    }
                    .id(_route)
                }
                .onChange(of: _route) { _ in UIApplication.shared.endEditing() }
            } else {
                NavigationStack(path: $_path) {
                    _list
                        .navigationTitle(.localized("Settings"))
                        .navigationDestination(for: SettingsRoute.self, destination: _destination)
                }
            }
        }
        .onChange(of: _tabSelection.pendingSettingsRoute) { route in
            _applyPendingRoute(route)
        }
        .onAppear {
            _applyPendingRoute(_tabSelection.pendingSettingsRoute)
        }
    }

    /// Handles a navigation request from elsewhere (e.g. an install setup alert)
    /// in both the split view and the compact stack.
    private func _applyPendingRoute(_ route: SettingsRoute?) {
        guard let route else { return }
        if _sizeClass == .regular {
            _route = route
        } else {
            _path = [route]
        }
        let tabSelection = _tabSelection
        DispatchQueue.main.async {
            tabSelection.pendingSettingsRoute = nil
        }
    }

    private var _list: some View {
        List(selection: _sizeClass == .regular ? $_route : nil) {
            if _search.isEmpty {
                _sections()
            } else {
                _results()
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $_search, placement: _sizeClass == .regular ? .navigationBarDrawer(displayMode: .always) : .automatic)
        .overlay {
            if !_search.isEmpty && _pageMatches.isEmpty && _settingMatches.isEmpty {
                NBContentUnavailable(
                    .localized("No Results"),
                    systemImage: "magnifyingglass",
                    description: .localized("No settings match your search.")
                )
            }
        }
    }
}

// MARK: - View extension
extension SettingsView {
    @ViewBuilder
    private func _sections() -> some View {
        NBSection(.localized("Signing")) {
            NavigationLink(value: SettingsRoute(page: .appleID)) {
                HStack {
                    Label {
                        NBTitleWithSubtitleView(
                            title: .localized("Apple ID"),
                            subtitle: AppleAccountStore.selected.map { account in
                                account.teamName.map { name in "\(account.email) · \(name)" } ?? account.email
                            } ?? .localized("No Apple ID")
                        )
                    } icon: {
                        Image(systemName: SettingsPage.appleID.systemImage)
                    }
                }
            }
            if let cert = selectedCertificate {
                CertificatesCellView(cert: cert)
            } else {
                Text(.localized("No Certificate"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            _link(.certificates)
        } footer: {
            Text(.localized("Sign with a certificate, or with your Apple ID."))
        }

        NBSection(.localized("General")) {
            _link(.appearance)
            _link(.tabBar)
            _link(.notifications)
        }

        NBSection(.localized("Signing")) {
            _link(.signingOptions)
            _link(.tweaks)
            _link(.installation)
            _link(.jit)
        }

        NBSection(.localized("Sources & Updates")) {
            _link(.sources)
            _link(.appUpdates)
            _link(.downloads)
            _link(.selfUpdates)
        }

        _files()

        NBSection(.localized("Data")) {
            _link(.storage)
            _link(.history)
            _link(.backup)
            _link(.logs)
            _link(.reset)
        }

        _feedback()
    }

    @ViewBuilder
    private func _results() -> some View {
        if !_pageMatches.isEmpty {
            Section {
                ForEach(_pageMatches, id: \.self) { _link($0) }
            }
        }
        if !_settingMatches.isEmpty {
            Section {
                ForEach(Array(_settingMatches.enumerated()), id: \.offset) { _, match in
                    NavigationLink(value: SettingsRoute(page: match.page, focus: match.title)) {
                        Label {
                            NBTitleWithSubtitleView(title: match.title, subtitle: match.page.title)
                        } icon: {
                            Image(systemName: match.page.systemImage)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func _destination(_ route: SettingsRoute) -> some View {
        if let focus = route.focus {
            SettingsFocusedPage(page: route.page, focus: focus)
        } else {
            route.page.destination
        }
    }

    private func _link(_ page: SettingsPage) -> some View {
        NavigationLink(value: SettingsRoute(page: page)) {
            HStack {
                Label(page.title, systemImage: page.systemImage)
                if page == .selfUpdates && _selfUpdate.available != nil {
                    Spacer()
                    Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                }
            }
        }
    }

    @ViewBuilder
    private func _feedback() -> some View {
        NBSection(.localized("Other")) {
            NavigationLink(value: SettingsRoute(page: .about)) {
                Label {
                    Text(verbatim: .localized("About %@", arguments: Bundle.main.name))
                } icon: {
					FRAppIconView(size: 20)
                }
            }
            
        }
    }
    
    @ViewBuilder
    private func _files() -> some View {
        NBSection(.localized("Files")) {
            _link(.filesCompression)
            _link(.webManager)
            Menu {
                Button(.localized("Open Documents"), systemImage: "folder") {
                    UIApplication.open(URL.documentsDirectory.toSharedDocumentsURL()!)
                }
                Button(.localized("Open Archives"), systemImage: "archivebox") {
                    UIApplication.open(FileManager.default.archives.toSharedDocumentsURL()!)
                }
                Button(.localized("Open Certificates"), systemImage: "checkmark.seal") {
                    UIApplication.open(FileManager.default.certificates.toSharedDocumentsURL()!)
                }
            } label: {
                Label(.localized("Open in Files"), systemImage: "folder")
            }
        }
    }
    
}
