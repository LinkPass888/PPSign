//
//  InstallationView.swift
//  PPSign
//
//  Created by samara on 3.06.2025.
//

import SwiftUI
import NimbleViews

// MARK: - View
struct InstallationView: View {
	@AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@AppStorage(LoopbackVPN.mobileDataFallbackKey) private var _serverOnMobileData = true
	@State private var _showMethodChangedAlert = false

	private let _installationMethods: [String] = [
		.localized("Server"),
		.localized("idevice")
	]
	
	// MARK: Body
    var body: some View {
		NBList(.localized("Installation")) {
			NBSection(.localized("Certificate Signing")) {
				Picker(.localized("Installation Type"), systemImage: "arrow.down.app", selection: $_installationMethod) {
					ForEach(_installationMethods.indices, id: \.description) { index in
						Text(_installationMethods[index]).tag(index)
					}
				}
				.settingsAnchor(.localized("Installation Type"))
			} footer: {
				Text(.localized("Server (Recommended):\nUses a locally hosted server and itms-services:// to install applications.\n\nIDevice (advanced):\nUses a VPN and a pairing file. Writes to AFC and manually calls installd, while monitoring install progress by using a callback\nAdvantage: It is very reliable, does not need SSL certificates or a externally hosted server. Rather, works similarly to a computer."))
			}
			
			if _installationMethod == 0 {
				ServerView()
			}

			if _installationMethod == 1 {
				NBSection(.localized("Mobile Data")) {
					Toggle(.localized("Use Server on Mobile Data"), systemImage: "antenna.radiowaves.left.and.right", isOn: $_serverOnMobileData)
						.settingsAnchor(.localized("Use Server on Mobile Data"))
				} footer: {
					Text(.localized("iOS blocks IDevice installs on cellular. When enabled, PPSign switches to Server instead."))
				}
			}
			
			NBSection(.localized("Apple ID Signing")) {
				HStack {
					Text(.localized("Installation Type"))
					Spacer()
					Text(.localized("idevice (Loopback)"))
						.foregroundStyle(.secondary)
				}
			} footer: {
				Text(.localized("Apple ID signed apps always install over idevice (loopback), whatever is chosen above. Using the local server can make iOS fail with \"iOS couldn't install the app. If a copy is already installed, delete it and try again.\""))
			}
		}
		.onChange(of: _installationMethod) { newValue in
			guard newValue == 1 else { return }
			_showMethodChangedAlert = true
		}
		.alert(.localized("Advanced Installation Method"), isPresented: $_showMethodChangedAlert) {
			Button(.localized("Switch Back"), role: .destructive) {
				_installationMethod = 0
			}
			Button(.localized("OK"), role: .cancel) {}
		} message: {
			Text(.localized(
				"This installation method is intended for advanced users only!\n\nIt requires a VPN and a pairing file from a PC.\n\nIts recommended you go back to the server installation method."
			))
		}
		.animation(.default, value: _installationMethod)
    }
}
