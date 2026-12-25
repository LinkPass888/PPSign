//
//  UpdatesSettingsView.swift
//  PPSign
//
//  Created by Ryuk on 05.07.2026.
//

import SwiftUI
import NimbleViews
import UIKit

struct UpdatesSettingsView: View {
	@ObservedObject private var _manager = SelfUpdateManager.shared
	@AppStorage("Feather.selfUpdateAutoCheck") private var _autoCheck: Bool = true
	@AppStorage("Feather.installationMethod") private var _method: Int = 1

	@State private var _selected: SelfUpdateRelease?


	var body: some View {
		NBList(.localized("PPSign Updates")) {
			_statusSection
			_optionsSection
			if !_manager.ignoredVersions.isEmpty { _ignoredSection }
			Section {
				NavigationLink(destination: AllVersionsView()) {
					Label(.localized("All Versions"), systemImage: "square.stack.3d.up")
				}
				.settingsAnchor(.localized("All Versions"))
			}
		}
		.sheet(item: $_selected) { release in
			SelfUpdateSheet(release: release, offersReminders: false)
		}
		.task {
			await _manager.check()
		}
	}

	// MARK: Status

	private var _statusSection: some View {
		NBSection(.localized("Current Version")) {
			HStack {
				Text(.localized("Installed"))
				Spacer()
				Text(Bundle.main.version).foregroundStyle(.secondary)
			}
			if let available = _manager.available {
				HStack {
					Label(String.localized("Update available: %@", arguments: available.version), systemImage: "arrow.up.circle.fill")
						.foregroundStyle(Color.accentColor)
					Spacer()
					Button(.localized("View")) { _selected = available }
						.font(.subheadline.bold())
				}
			} else if let latest = _manager.latest {
				HStack {
					VStack(alignment: .leading, spacing: 2) {
						Text(.localized("Latest Release"))
						Text(latest.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
					}
					Spacer()
					Button(latest.isInstalled ? .localized("Reinstall") : .localized("Install")) { _selected = latest }
						.font(.subheadline.bold())
				}
			}
			Button {
				Task { await _manager.check() }
			} label: {
				HStack {
					Text(.localized("Check for Updates"))
					Spacer()
					if _manager.isChecking { ProgressView() }
				}
			}
			.disabled(_manager.isChecking)
		}
	}

	// MARK: Options

	private var _optionsSection: some View {
		Group {
			NBSection(.localized("Options")) {
				Toggle(.localized("Automatic Update Checks"), isOn: $_autoCheck)
					.settingsAnchor(.localized("Automatic Update Checks"))
			} footer: {
				VStack(alignment: .leading, spacing: 6) {
					Text(_method == 0
						 ? .localized("Server: your certificate is sent over HTTPS, the update is signed remotely, and iOS installs it. No pairing file needed.")
						 : .localized("IDevice: the update is signed on-device and installed over a pairing file."))
					Text(_updateHint)
				}
			}

			if _method == 1 {
				Section {
					if !_manager.hasPairing {
						Label(_pairingHint, systemImage: "exclamationmark.triangle.fill")
							.font(.footnote)
							.foregroundStyle(.secondary)
					}
				} footer: {
					Text(.localized("IDevice updates need the loopback VPN connected. Enable LocalDevVPN, then update."))
				}
			} else if _manager.updateIdentity.isAppleID {
				Section {
					Label(.localized("Apple ID updates are signed on this device and need IDevice. Switch to idevice in Settings → Installation, then try again."), systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
			} else if !_manager.isServerConfigured {
				Section {
					Label(.localized("The updater server isn't available in this build."), systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
			}
		}
	}

	private var _pairingHint: String {
		_manager.updateIdentity.isAppleID
			? String.localized("IDevice updates need a pairing file. Set it up in Settings → Installation, then try again.")
			: String.localized("IDevice updates need a pairing file. Set it up in Installation settings, or switch to Server.")
	}

	private var _updateHint: String {
		switch _manager.updateIdentity {
		case .appleID(let teamID, _):
			if let teamID {
				return String.localized("PPSign is installed with an Apple ID (team %@). Updates are signed with your Apple ID on this device and need IDevice.", arguments: teamID)
			}
			return .localized("PPSign is installed with an Apple ID. Updates are signed with your Apple ID on this device and need IDevice.")
		case .certificate:
			return .localized("Sign with the certificate you first installed PPSign with, or iOS won't update it in place.")
		case .unknown:
			return .localized("Updates must be signed with the certificate or Apple ID you first installed PPSign with, or iOS won't update it in place.")
		}
	}

	// MARK: Ignored

	private var _ignoredSection: some View {
		NBSection(.localized("Ignored Versions")) {
			ForEach(Array(_manager.ignoredVersions).sorted { SelfUpdateManager.compare($0, $1) == .orderedDescending }, id: \.self) { version in
				HStack {
					Text(version)
					Spacer()
					Button(.localized("Resume")) { _manager.unignore(version) }
						.font(.subheadline)
				}
			}
		}
	}

}
