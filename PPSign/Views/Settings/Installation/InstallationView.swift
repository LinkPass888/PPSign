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
	@Environment(\.settingsFocus) private var _focus
	@AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@State private var _showMethodChangedAlert = false
	@State private var _suppressMethodAlert = false
	@State private var _showAdvanced = false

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
				Text(_installationMethod == 0
					? .localized("Installs through a local server. Recommended for most people.")
					: .localized("Installs directly with a pairing file. Reliable, and needs no SSL certificate."))
			}
			
			if _installationMethod == 0 {
				ServerView()

				NBSection(.localized("Apple ID Signing")) {
					Button {
						_suppressMethodAlert = true
						_installationMethod = 1
					} label: {
						Label(.localized("Manage Pairing & Loopback"), systemImage: "link")
					}
				} footer: {
					Text(.localized("Apple ID signed apps always install through idevice (loopback)."))
				}
			}

			if _installationMethod == 1 {
				TunnelView(showAdvanced: $_showAdvanced)
			}
		}
		.onAppear(perform: _applyFocus)
		.onChange(of: _focus) { _ in _applyFocus() }
		.navigationDestination(isPresented: $_showAdvanced) {
			TunnelAdvancedView()
		}
		.onChange(of: _installationMethod) { newValue in
			if _suppressMethodAlert {
				_suppressMethodAlert = false
				return
			}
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

// MARK: - View extension
private extension InstallationView {
	/// Settings search lands here for both Server and idevice rows; show the
	/// matching installation method so the searched anchor exists.
	func _applyFocus() {
		guard let focus = _focus else { return }
		let tunnelAnchors: [String] = [
			.localized("Pairing"),
			.localized("Loopback"),
			.localized("Direct Lockdown (No VPN)"),
			.localized("WireGuard Loopback"),
			.localized("Start LocalDevVPN when needed"),
			.localized("Refresh Status"),
			.localized("Device IP")
		]
		let serverAnchors: [String] = [
			.localized("Server Type"),
			.localized("Detect Failed Installs")
		]
		if tunnelAnchors.contains(focus), _installationMethod != 1 {
			_suppressMethodAlert = true
			_installationMethod = 1
		} else if serverAnchors.contains(focus), _installationMethod != 0 {
			_installationMethod = 0
		}
	}
}
