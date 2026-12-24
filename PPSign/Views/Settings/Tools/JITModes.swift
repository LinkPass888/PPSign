//
//  JITModes.swift
//  PPSign
//
//  How JIT stays on, following SideInstaller: attach-and-detach, or stay
//  attached answering the app's breakpoint calls (universal / legacy /
//  Geode). Automatic picks by app name on devices that need regions
//  prepared (iOS 26+ TXM chips).
//

import Foundation

enum JITProtocol: Hashable {
	case detach
	case universal
	case legacy(regions: Int)
	case geode

	var staysAttached: Bool { self != .detach }

	var name: String {
		switch self {
		case .detach: "detach"
		case .universal: "universal"
		case .legacy(let regions): "legacy(regions: \(regions))"
		case .geode: "geode"
		}
	}
}

enum JITMode: String, CaseIterable, Identifiable {
	case automatic
	case detach
	case universal
	case legacy
	case geode

	var id: String { rawValue }

	var title: String {
		switch self {
		case .automatic: .localized("Automatic")
		case .detach: .localized("Attach and detach")
		case .universal: .localized("Universal")
		case .legacy: .localized("Legacy")
		case .geode: "Geode"
		}
	}

	static func mode(for bundleID: String) -> JITMode {
		let all = UserDefaults.standard.dictionary(forKey: "PPSign.jitModes") as? [String: String] ?? [:]
		return all[bundleID].flatMap(JITMode.init(rawValue:)) ?? .automatic
	}

	static func setMode(_ mode: JITMode, for bundleID: String) {
		var all = UserDefaults.standard.dictionary(forKey: "PPSign.jitModes") as? [String: String] ?? [:]
		all[bundleID] = mode.rawValue
		UserDefaults.standard.set(all, forKey: "PPSign.jitModes")
	}
}

enum JITDevice {
	static var preparesRegions: Bool {
		let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
		guard major >= 26 else { return false }
		var size = 0
		sysctlbyname("hw.machine", nil, &size, nil, 0)
		var model = [CChar](repeating: 0, count: size)
		sysctlbyname("hw.machine", &model, &size, nil, 0)
		let machine = String(cString: model)
		let family = machine.prefix { $0.isLetter }
		let numbers = machine.dropFirst(family.count).split(separator: ",").compactMap { Int($0) }
		guard numbers.count == 2 else { return major >= 27 }
		if major >= 27 {
			return !(family == "iPad" && numbers[0] == 8 && (9...12).contains(numbers[1]))
		}
		switch family {
		case "iPhone", "iPad": return numbers[0] >= 14
		default: return false
		}
	}
}

enum JITApps {
	private static let known: [String: JITProtocol] = {
		var table: [String: JITProtocol] = [:]
		for name in ["Amethyst", "Andarium", "MeloNX", "XeniOS", "MeloCafé", "Manic EMU", "DukeX",
		             "TachyonU", "touchHLE", "HyperHLE", "Applesauce", "RPCS3", "AetherPS4",
		             "Husk", "Utsuro", "Henge"] {
			table[key(name)] = .universal
		}
		for name in ["UTM", "DolphiniOS", "Flycast", "ARMSX2 iOS"] {
			table[key(name)] = .legacy(regions: 1)
		}
		table[key("maciOS")] = .legacy(regions: 3)
		table[key("Geode")] = .geode
		return table
	}()

	static func key(_ name: String) -> String {
		name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
			.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	static func resolve(_ mode: JITMode, appName: String) -> JITProtocol {
		switch mode {
		case .automatic:
			guard JITDevice.preparesRegions else { return .detach }
			return known[key(appName)] ?? .universal
		case .detach: return .detach
		case .universal: return .universal
		case .legacy:
			if case .legacy(let regions)? = known[key(appName)] {
				return .legacy(regions: regions)
			}
			return .legacy(regions: 1)
		case .geode: return .geode
		}
	}
}
