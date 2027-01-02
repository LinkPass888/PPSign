//  Detail for a sideloaded app, mirroring SideInstaller's My Apps detail.

import SwiftUI
import NimbleViews

struct SideloadedDetailView: View {
	/// Device-enumerated app, when paired.
	var deviceApp: RustEngine.SideloadedApp?
	/// Local library record, when PPSign signed it here.
	var localApp: Signed?
	/// Optional source icon URL, matching the library row fallback chain.
	var sourceIconURL: URL?
	var onReSign: ((Signed) -> Void)?
	var onDeleteRecord: ((Signed) -> Void)?

	@Environment(\.dismiss) private var _dismiss

	private var _name: String {
		deviceApp?.name ?? localApp?.name ?? deviceApp?.bundleID ?? .localized("Unknown")
	}

	private var _bundleID: String {
		deviceApp?.bundleID ?? localApp?.identifier ?? ""
	}

	private var _version: String? {
		deviceApp?.version ?? localApp?.version
	}

	private var _expiry: Date? {
		[
			deviceApp.flatMap { AppleIDSideloadedResolver.expiry(for: $0) },
			localApp.flatMap { AppleIDSideloadedResolver.expiry(for: $0) },
		]
		.compactMap { $0 }
		.max()
	}

	private var _isAppleIDSigned: Bool {
		AppleIDSideloadedResolver.isAppleIDSigned(deviceApp: deviceApp, localApp: localApp)
	}

	private func _detailedExpiryText(for expiry: Date, fallback: String) -> String {
		guard let remaining = AppleIDSideloadedResolver.remainingText(until: expiry), !remaining.isEmpty else {
			return fallback
		}
		return remaining
	}

	private var _signer: String {
		if let signer = deviceApp?.signerIdentity, !signer.isEmpty {
			return signer
		}
		if let localApp, let cert = Storage.shared.getCertificate(from: localApp) {
			return cert.nickname
				?? Storage.shared.getProvisionFileDecoded(for: cert)?.Name
				?? .localized("Certificate")
		}
		if let account = AppleAccountStore.selected {
			return account.email
		}
		return .localized("Apple ID")
	}

	private var _identityKind: String {
		_isAppleIDSigned ? .localized("Apple ID") : .localized("Certificate")
	}

	var body: some View {
		NBList(.localized("Sideloaded App"), displayMode: .inline) {
			Section {
				HStack(spacing: 16) {
					FRInstalledAppIconView(
						bundleID: _bundleID,
						localApp: localApp,
						sourceIconURL: sourceIconURL,
						size: 72,
						cachesIcon: _isAppleIDSigned
					)
					VStack(alignment: .leading, spacing: 4) {
						Text(_name)
							.font(.title3.weight(.semibold))
						Text(_bundleID)
							.font(.footnote)
							.foregroundStyle(.secondary)
							.textSelection(.enabled)
					}
				}
				.padding(.vertical, 4)
			}

			NBSection(.localized("Information")) {
				_row(.localized("Version"), _version ?? .localized("Unknown"))
				_row(.localized("Signed With"), "\(_identityKind) · \(_signer)")
				if let teamID = deviceApp?.teamID {
					_row(.localized("Team"), teamID)
				}
				if let profileName = deviceApp?.profileName {
					_row(.localized("Provisioning Profile"), profileName)
				}
				if let expiry = _expiry {
					HStack {
						Text(.localized("Expires"))
						Spacer()
						let info = expiry.expirationInfo()
						let tint = _isAppleIDSigned
							? SelfSignedExpiryStyle.color(for: expiry)
							: info.color
						let text = _detailedExpiryText(for: expiry, fallback: info.formatted)
						Label(text, systemImage: info.icon)
							.foregroundStyle(tint)
					}
					_row(
						.localized("Expiration Date"),
						expiry.formatted(date: .abbreviated, time: .shortened)
					)
				}
				if let date = localApp?.date {
					_row(
						.localized("Signed"),
						date.formatted(date: .abbreviated, time: .shortened)
					)
				}
			}

			if let localApp {
				Section {
					Button {
						_dismiss()
						onReSign?(localApp)
					} label: {
						Label(.localized("Re-sign"), systemImage: "signature")
					}
					Button(role: .destructive) {
						onDeleteRecord?(localApp)
						_dismiss()
					} label: {
						Label(.localized("Delete Local Record"), systemImage: "trash")
					}
				} footer: {
					Text(.localized("Deleting the local record does not uninstall the app from this device."))
				}
			}
		}
	}

	private func _row(_ title: String, _ value: String) -> some View {
		HStack {
			Text(title)
			Spacer()
			Text(value)
				.foregroundStyle(.secondary)
				.multilineTextAlignment(.trailing)
		}
	}
}
