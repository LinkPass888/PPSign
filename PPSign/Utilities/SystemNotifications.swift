//
//  SystemNotifications.swift
//  PPSign
//
//  Categories and per-category switches for notifications shown outside
//  the app. Each category is registered with the notification center and
//  stamped on the content, and posting is gated by the user's switch in
//  Settings → Notifications.
//

import Foundation
import UserNotifications

enum SystemNotificationCategory: String, CaseIterable {
	case downloads = "ppsign.downloads"
	case imports = "ppsign.imports"
	case refresh = "ppsign.refresh"
	case pairing = "ppsign.pairing"
	case certificate = "ppsign.certificate"
	case background = "ppsign.background"

	var title: String {
		switch self {
		case .downloads: .localized("Downloads")
		case .imports: .localized("Imports")
		case .refresh: .localized("Refresh Signatures")
		case .pairing: .localized("Pairing")
		case .certificate: .localized("Certificate Expiry")
		case .background: .localized("Background Tasks")
		}
	}

	var systemImage: String {
		switch self {
		case .downloads: "arrow.down.circle"
		case .imports: "square.and.arrow.down"
		case .refresh: "arrow.clockwise.circle"
		case .pairing: "link.circle"
		case .certificate: "checkmark.seal"
		case .background: "moon.circle"
		}
	}

	var enabledKey: String {
		// Certificate reminders already had a switch and a stored key.
		self == .certificate ? CertificateReminders.enabledKey : "PPSign.notify.\(rawValue)"
	}

	var isEnabled: Bool {
		UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
	}

	/// Registers every category so the system knows them by name.
	static func registerAll() {
		let categories = Set(allCases.map {
			UNNotificationCategory(identifier: $0.rawValue, actions: [], intentIdentifiers: [])
		})
		UNUserNotificationCenter.current().setNotificationCategories(categories)
	}
}

extension UNMutableNotificationContent {
	/// Stamps the category on the content; returns false when the user has
	/// this category switched off and the notification must not be posted.
	func applyCategory(_ category: SystemNotificationCategory) -> Bool {
		categoryIdentifier = category.rawValue
		return category.isEnabled
	}
}

extension SystemNotificationCategory {
	/// Posts an outside-app notification in this category, honoring its switch.
	func post(title: String, body: String, identifier: String) {
		guard isEnabled else { return }
		let content = UNMutableNotificationContent()
		content.title = title
		content.body = body
		content.sound = .default
		content.categoryIdentifier = rawValue
		UNUserNotificationCenter.current().add(
			UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
		)
	}
}
