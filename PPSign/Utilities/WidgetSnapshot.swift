//
//  WidgetSnapshot.swift
//  PPSign
//

import Foundation

struct WidgetSnapshot: Codable, Equatable {
	/// The Apple ID signed app whose 7-day profile ends first.
	struct AppleID: Codable, Equatable {
		var name: String
		var bundleID: String
		var expiration: Date
	}

	struct Update: Codable, Equatable, Identifiable {
		var id: String
		var name: String
		var version: String
		var icon: Data?
	}

	struct Download: Codable, Equatable, Identifiable {
		enum State: String, Codable {
			case running, paused, processing, finished, failed
		}

		var id: String
		var name: String
		var icon: Data?
		var state: State
		var start: Date?
		var end: Date?

		var isActive: Bool { state != .finished && state != .failed }
	}

	/// Optional, so a snapshot saved before the switch to Apple ID (with the
	/// old `certificate` key) still decodes.
	var appleID: AppleID?
	var updates: [Update] = []
	var updateCount = 0
	var downloads: [Download] = []

	/// Every certificate allows different groups, so read them from the signature
	private static let _files: [URL] = {
		let entitlements = Bundle.main.executableURL.flatMap(MachOEntitlements.read(forExecutableAt:))
		let groups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []
		return groups
			.compactMap(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:))
			.map { $0.appendingPathComponent("widget.json") }
	}()

	static func load() -> WidgetSnapshot? {
		_files.lazy.compactMap { try? Data(contentsOf: $0) }.first.flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
	}

	func save() {
		guard let data = try? JSONEncoder().encode(self) else { return }
		Self._files.forEach { try? data.write(to: $0, options: .atomic) }
	}
}
