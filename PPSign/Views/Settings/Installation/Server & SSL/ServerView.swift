//
//  ServerView.swift
//  PPSign
//
//  Created by samara on 6.05.2025.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct ServerView: View {
	@Environment(\.scenePhase) private var _scenePhase
	@AppStorage("Feather.ipFix") private var _ipFix: Bool = false
	@AppStorage("Feather.serverMethod") private var _serverMethod: Int = 0
	@AppStorage(AppInstaller.detectsRejectionKey) private var _detectsRejection: Bool = true
	@State private var _isTrusted = false
	private let _serverMethods: [String] = [.localized("Fully Local"), .localized("Semi Local")]
	
	// MARK: Body
	var body: some View {
		Group {
			Section {
				Picker(.localized("Server Type"), systemImage: "server.rack", selection: $_serverMethod) {
					ForEach(_serverMethods.indices, id: \.description) { index in
						Text(_serverMethods[index]).tag(index)
					}
				}
				.settingsAnchor(.localized("Server Type"))
				Toggle(.localized("Only use localhost address"), systemImage: "lifepreserver", isOn: $_ipFix)
					.disabled(_serverMethod != 1)
			}
			
			if _serverMethod == 0 {
				_certificateSection
			}

			Section {
				Toggle(.localized("Detect Failed Installs"), systemImage: "exclamationmark.shield", isOn: $_detectsRejection)
					.settingsAnchor(.localized("Detect Failed Installs"))
			} footer: {
				Text(.localized("Shows an error when iOS rejects an app, like an update signed with a different certificate. Turn it off if installs that worked show as failed."))
			}
		}
		.task { _refreshTrust() }
		.onChange(of: _scenePhase) { phase in
			if phase == .active { _refreshTrust() }
		}
	}
}

// MARK: - View extension
private extension ServerView {
	var _certificateSection: some View {
		Section {
			LabeledContent(.localized("Status")) {
				Text(_isTrusted ? .localized("Trusted") : .localized("Not Trusted"))
					.foregroundStyle(_isTrusted ? .green : .orange)
			}
			Button(.localized("Install Profile"), systemImage: "arrow.down.doc") {
				do {
					try LocalCertificateProfileServer.open()
				} catch {
					UIAlertController.showAlertWithOk(title: .localized("Certificate"), message: error.localizedDescription)
				}
			}
		} footer: {
			Text(.localized("After installing the profile, turn on full trust for it in Settings › General › About › Certificate Trust Settings."))
		}
	}

	func _refreshTrust() {
		try? LocalCertificate.prepare()
		_isTrusted = LocalCertificate.isTrusted
	}
}
