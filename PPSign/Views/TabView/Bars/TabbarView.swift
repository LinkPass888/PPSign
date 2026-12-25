//
//  TabbarView.swift
//  feather
//
//  Created by samara on 23.03.2025.
//
import SwiftUI

struct TabbarView: View {
    // @ObservedObject (not @StateObject) so we share DownloadButtonView's instance
    @ObservedObject private var tabSelection = TabSelectionObserver.shared
    @ObservedObject private var updateChecker = AppUpdateChecker.shared
    @ObservedObject private var _tweakManager = TweakManager.shared
    @ObservedObject private var _tabPrefs = TabBarPreferences.shared
    @AppStorage("Feather.showSourcesUpdateBadge") private var _showSourcesUpdateBadge: Bool = true

    // This TabView resets every page when a tab comes or goes, so changes wait until Settings is left
    @State private var _heldTabs = TabBarPreferences.shared.visibleTabs.placed

    private var _tabs: [PlacedTab] {
        tabSelection.selectedTab == .settings ? _heldTabs : _tabPrefs.visibleTabs.placed
    }

    private var tabSelectionBinding: Binding<TabEnum> {
        Binding(
            get: { _tabs.contains { $0.tab == tabSelection.selectedTab } ? tabSelection.selectedTab : _tabPrefs.resolvedLaunchTab },
            set: { newValue in
                if newValue == tabSelection.selectedTab && newValue == .sources {
                    tabSelection.sourcesRetapped.toggle()
                }
                tabSelection.selectedTab = newValue
            }
        )
    }

    private func _badge(for tab: TabEnum) -> Int {
        if tab == .library && _showSourcesUpdateBadge { return updateChecker.updateCount }
        if tab == .tweaks { return _tweakManager.defaultInjectCount }
        return 0
    }

    var body: some View {
        TabView(selection: tabSelectionBinding) {
            ForEach(_tabs, id: \.self) { placed in
                TabEnum.view(for: placed.tab)
                    .environmentObject(tabSelection)
                    .tabItem {
                        Label(placed.tab.title, systemImage: placed.tab.icon)
                    }
                    .badge(_badge(for: placed.tab))
                    .tag(placed.tab)
            }
        }
        .onChange(of: tabSelection.selectedTab) { _ in _heldTabs = _tabPrefs.visibleTabs.placed }
    }
}
