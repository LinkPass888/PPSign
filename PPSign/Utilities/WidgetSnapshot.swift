//
//  WidgetSnapshot.swift
//  PPSign
//

import Foundation

struct WidgetSnapshot: Codable, Equatable, Sendable {
	/// An Apple ID signed app and when its 7-day profile ends.
	struct AppleID: Codable, Equatable, Identifiable, Sendable {
		var name: String
		var bundleID: String
		var expiration: Date

		var id: String { bundleID }
	}

	struct Update: Codable, Equatable, Identifiable, Sendable {
		var id: String
		var name: String
		var version: String
		var icon: Data?
	}

	struct Download: Codable, Equatable, Identifiable, Sendable {
		enum State: String, Codable, Sendable {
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

	/// The Apple ID signed app whose profile ends first, for the widgets that
	/// show one. Optional, so a snapshot saved before the switch to Apple ID
	/// (with the old `certificate` key) still decodes.
	var appleID: AppleID?
	/// Every Apple ID signed app, soonest expiry first. Absent in snapshots
	/// saved before this list existed; decoding then falls back to `appleID`.
	var appleIDApps: [AppleID] = []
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

extension WidgetSnapshot {
	private enum CodingKeys: String, CodingKey {
		case appleID, appleIDApps, updates, updateCount, downloads
	}

	init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		let single = try container.decodeIfPresent(AppleID.self, forKey: .appleID)
		appleID = single
		// A snapshot saved before the app list only stored the soonest one.
		appleIDApps = try container.decodeIfPresent([AppleID].self, forKey: .appleIDApps)
			?? single.map { [$0] } ?? []
		updates = try container.decodeIfPresent([Update].self, forKey: .updates) ?? []
		updateCount = try container.decodeIfPresent(Int.self, forKey: .updateCount) ?? 0
		downloads = try container.decodeIfPresent([Download].self, forKey: .downloads) ?? []
	}

	func encode(to encoder: Encoder) throws {
		var container = encoder.container(keyedBy: CodingKeys.self)
		try container.encodeIfPresent(appleID, forKey: .appleID)
		try container.encode(appleIDApps, forKey: .appleIDApps)
		try container.encode(updates, forKey: .updates)
		try container.encode(updateCount, forKey: .updateCount)
		try container.encode(downloads, forKey: .downloads)
	}
}
