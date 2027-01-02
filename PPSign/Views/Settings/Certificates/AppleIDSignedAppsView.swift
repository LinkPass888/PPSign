//  Apple ID signed sideloaded apps: every App ID on the signed-in Apple ID's
//  developer team and when it expires, read from Apple's developer portal.

import SwiftUI
import NimbleViews

struct AppleIDSignedAppsView: View {
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _apps: [RustEngine.AppIDEntry] = []
	@State private var _isLoading = false
	@State private var _error: String?

	private static let _dayHourFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.day, .hour]
		formatter.maximumUnitCount = 2
		return formatter
	}()

	private static let _hourMinuteFormatter: DateComponentsFormatter = {
		let formatter = DateComponentsFormatter()
		formatter.unitsStyle = .full
		formatter.allowedUnits = [.hour, .minute]
		formatter.maximumUnitCount = 1
		return formatter
	}()

	var body: some View {
		NBList(.localized("Signed Apps")) {
			Section {
				if _isLoading && _apps.isEmpty {
					HStack { ProgressView(); Text(.localized("Loading…")) }
				} else if _apps.isEmpty && _error == nil {
					Text(.localized("No App IDs. Add an Apple ID first."))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				ForEach(_apps) { app in
					VStack(alignment: .leading, spacing: 2) {
						Text(app.name.isEmpty ? app.identifier : app.name)
							.font(.body.weight(.semibold))
						Text(app.identifier)
							.font(.footnote)
							.foregroundStyle(.secondary)
							.lineLimit(1)
							.truncationMode(.tail)
						Text(_expiryText(for: app.expirationDate))
							.font(.footnote)
							.foregroundStyle(.secondary)
					}
				}
			}
			if let _error {
				Section {
					Label(_error, systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.red)
				}
			}
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				if _isLoading {
					ProgressView()
				} else {
					Button {
						_load()
					} label: {
						Image(systemName: "arrow.clockwise")
							.accessibilityLabel(String.localized("Refresh"))
					}
				}
			}
		}
		.onAppear(perform: _load)
	}

	private func _load() {
		_isLoading = true
		_error = nil
		Task {
			do {
				let apps = try await _engine.appIDs()
				// Latest expiry first: the soonest expiry and already expired
				// apps sit at the bottom. Apps with no expiry go last, in a
				// stable order.
				_apps = apps.sorted { lhs, rhs in
					switch (lhs.expirationDate, rhs.expirationDate) {
					case let (l?, r?):
						if l != r { return l > r }
						return lhs.identifier < rhs.identifier
					case (_?, nil):
						return true
					case (nil, _?):
						return false
					case (nil, nil):
						return lhs.identifier < rhs.identifier
					}
				}
			} catch {
				_error = error.localizedDescription
			}
			_isLoading = false
		}
	}

	private func _expiryText(for expiration: Date?) -> String {
		guard let expiration else { return .localized("No expiration time") }
		let dateText = expiration.formatted(date: .abbreviated, time: .shortened)
		let now = Date()
		guard expiration > now else {
			return String.localized("Expired %@", arguments: dateText)
		}
		let interval = expiration.timeIntervalSince(now)
		let raw: String
		if interval >= 86_400 {
			let totalHours = Int(interval / 3_600)
			raw = Self._dayHourFormatter.string(
				from: DateComponents(day: totalHours / 24, hour: totalHours % 24)
			) ?? ""
		} else {
			raw = Self._hourMinuteFormatter.string(from: now, to: expiration) ?? ""
		}
		let remaining = SelfSignedExpiryStyle.spacingCJKUnits(raw)
		return String.localized("Remaining %@ · Expires %@", arguments: remaining, dateText)
	}
}
