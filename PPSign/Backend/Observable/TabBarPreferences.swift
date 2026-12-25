//
//  TabBarPreferences.swift
//  PPSign
//
//  Source of truth for tab bar order, visibility, labels, shrink-on-scroll and
//  default launch tab. Default tabs carry no native `.customizationID`, so order
//  is purely the ForEach order — no conflict with `.tabViewCustomization` (which
//  only governs Certificates + Sources).
//

import UIKit
import NimbleExtensions

final class TabBarPreferences: ObservableObject {
	static let shared = TabBarPreferences()

	/// `settings` excluded so the user can always reach this screen to undo changes.
	static let hideableTabs: [TabEnum] = [.sources, .library, .tweaks, .downloads]
	/// Matches upstream: the Downloads tab is hidden by default; it can be turned back on in tab bar settings or Downloads settings.
	static let hiddenByDefault: Set<TabEnum> = [.downloads]

	/// The shrink-on-scroll bar only exists on iPhone tab bars
	static let canCollapse = UIDevice.current.userInterfaceIdiom == .phone

	@Published private(set) var order: [TabEnum]
	@Published private(set) var hidden: Set<TabEnum>
	@Published var showsNames: Bool {
		didSet { _save() }
	}
	@Published var collapses: Bool {
		didSet { _save() }
	}
	@Published var defaultLaunch: TabEnum {
		didSet { _save() }
	}

	private let _key = "Feather.tabBarPreferences"

	private struct Stored: Codable {
		var order: [String]
		var hidden: [String]
		var defaultLaunch: String
		var showsNames: Bool?
		var collapses: Bool?

		// Was named after the feature while it was being tested
		enum CodingKeys: String, CodingKey {
			case order, hidden, defaultLaunch, showsNames
			case collapses = "shrinksWhileScrolling"
		}

		init(order: [String], hidden: [String], defaultLaunch: String, showsNames: Bool, collapses: Bool) {
			self.order = order
			self.hidden = hidden
			self.defaultLaunch = defaultLaunch
			self.showsNames = showsNames
			self.collapses = collapses
		}

		// Tolerant so a future non-optional field can't fail the whole decode and reset the bar.
		init(from decoder: Decoder) throws {
			let c = try decoder.container(keyedBy: CodingKeys.self)
			order = try c.decodeIfPresent([String].self, forKey: .order) ?? []
			hidden = try c.decodeIfPresent([String].self, forKey: .hidden) ?? []
			defaultLaunch = try c.decodeIfPresent(String.self, forKey: .defaultLaunch) ?? TabEnum.library.rawValue
			showsNames = try c.decodeIfPresent(Bool.self, forKey: .showsNames)
			collapses = try c.decodeIfPresent(Bool.self, forKey: .collapses)
		}
	}

	private init() {
		let defaults = UserDefaults.standard

		var loadedOrder = TabEnum.defaultTabs
		var loadedHidden = Self.hiddenByDefault
		var loadedLaunch: TabEnum = .library
		var loadedNames = true
		var loadedCollapses = false

		if
			let data = defaults.data(forKey: _key),
			let stored = try? JSONDecoder().decode(Stored.self, from: data)
		{
			loadedOrder = stored.order.compactMap { TabEnum(rawValue: $0) }
			loadedHidden = Set(stored.hidden.compactMap { TabEnum(rawValue: $0) })
				.union(Self.hiddenByDefault.filter { !loadedOrder.contains($0) })
			loadedLaunch = TabEnum(rawValue: stored.defaultLaunch) ?? .library
			loadedNames = stored.showsNames ?? true
			loadedCollapses = stored.collapses ?? false
		} else if defaults.object(forKey: "Feather.showTweaksTab") != nil,
				  defaults.bool(forKey: "Feather.showTweaksTab") == false {
			// Migrate the old showTweaksTab toggle.
			loadedHidden.insert(.tweaks)
		}

		self.order = loadedOrder
		self.hidden = loadedHidden
		self.defaultLaunch = loadedLaunch
		self.showsNames = loadedNames
		self.collapses = loadedCollapses

		_normalize()
	}

	// MARK: Derived

	/// Default tabs in saved order (stale dropped, new ones go before Settings).
	var orderedTabs: [TabEnum] {
		var result = order.filter { TabEnum.defaultTabs.contains($0) }
		for tab in TabEnum.defaultTabs where !result.contains(tab) {
			result.insert(tab, at: result.firstIndex(of: .settings) ?? result.endIndex)
		}
		return result
	}

	var visibleTabs: [TabEnum] {
		orderedTabs.filter { !hidden.contains($0) }
	}

	/// Tabs that sit in the bar itself (no floating tab in PPSign)
	var barTabs: [TabEnum] { visibleTabs }

	/// Before iOS 18 the tab bar only changes once Settings is left
	var delayNote: String? {
		if #available(iOS 18, *) { return nil }
		guard TabSelectionObserver.shared.selectedTab == .settings else { return nil }
		return .localized("The tab bar changes when you leave Settings.")
	}

	func isHideable(_ tab: TabEnum) -> Bool {
		Self.hideableTabs.contains(tab)
	}

	func isHidden(_ tab: TabEnum) -> Bool {
		hidden.contains(tab)
	}

	/// Launch tab, guaranteed to be visible.
	var resolvedLaunchTab: TabEnum {
		visibleTabs.contains(defaultLaunch) ? defaultLaunch : (visibleTabs.first ?? .library)
	}

	var isDefault: Bool {
		order == TabEnum.defaultTabs && hidden == Self.hiddenByDefault
			&& defaultLaunch == .library && showsNames && !collapses
	}

	// MARK: Mutations

	func setHidden(_ tab: TabEnum, _ value: Bool) {
		guard isHideable(tab) else { return }
		if value { hidden.insert(tab) } else { hidden.remove(tab) }
		_normalize()
		_save()
	}

	func reset() {
		order = TabEnum.defaultTabs
		hidden = Self.hiddenByDefault
		defaultLaunch = .library
		showsNames = true
		collapses = false
	}

	func move(from source: IndexSet, to destination: Int) {
		var current = orderedTabs
		current.move(fromOffsets: source, toOffset: min(destination, current.count))
		order = current
		_save()
	}

	// MARK: Internal

	private func _normalize() {
		order = orderedTabs
		if !visibleTabs.contains(defaultLaunch) {
			defaultLaunch = visibleTabs.first ?? .library
		}
	}

	private func _save() {
		let stored = Stored(
			order: orderedTabs.map { $0.rawValue },
			hidden: hidden.map { $0.rawValue },
			defaultLaunch: defaultLaunch.rawValue,
			showsNames: showsNames,
			collapses: collapses
		)
		if let data = try? JSONEncoder().encode(stored) {
			UserDefaults.standard.set(data, forKey: _key)
		}
		objectWillChange.send()
	}
}

struct PlacedTab: Hashable {
	let index: Int
	let tab: TabEnum
}

extension Array where Element == TabEnum {
	// Moved tabs otherwise keep stale UIKit images.
	var placed: [PlacedTab] {
		enumerated().map { PlacedTab(index: $0.offset, tab: $0.element) }
	}
}
