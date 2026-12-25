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
	@Environment(\.scenePhase) private var _scenePhase
	@Environment(\.settingsFocus) private var _focus
	@AppStorage("Feather.installationMethod") private var _installationMethod: Int = 0
	@State private var _showMethodChangedAlert = false
	@State private var _suppressMethodAlert = false
	@State private var _hasPairingFile = false
	@State private var _isLoopbackOn = false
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
				Text(.localized("Server (Recommended):\nUses a locally hosted server and itms-services:// to install applications.\n\nIDevice (advanced):\nUses a VPN and a pairing file. Writes to AFC and manually calls installd, while monitoring install progress by using a callback\nAdvantage: It is very reliable, does not need SSL certificates or a externally hosted server. Rather, works similarly to a computer."))
			}
			
			if _installationMethod == 0 {
				ServerView()
			}

			if _installationMethod == 1 {
				TunnelView(showAdvanced: $_showAdvanced)
			}
			
			NBSection(.localized("Apple ID Signing")) {
				HStack {
					Text(.localized("Installation Type"))
					Spacer()
					Text(.localized("idevice (Loopback)"))
						.foregroundStyle(.secondary)
				}
				HStack(spacing: 12) {
					Image(systemName: _hasPairingFile ? "checkmark.circle.fill" : "circle.dashed")
						.foregroundStyle(_hasPairingFile ? Color.green : Color.secondary)
					Text(.localized("Pairing"))
					Spacer()
					Text(_pairingSummary)
						.foregroundStyle(.secondary)
				}
				HStack(spacing: 12) {
					Image(systemName: _isLoopbackOn ? "checkmark.circle.fill" : "circle.dashed")
						.foregroundStyle(_isLoopbackOn ? Color.green : Color.secondary)
					Text(.localized("Loopback"))
					Spacer()
					Text(_loopbackSummary)
						.foregroundStyle(.secondary)
				}
				if _installationMethod != 1 {
					Button {
						_suppressMethodAlert = true
						_installationMethod = 1
					} label: {
						Label(.localized("Manage Pairing & Loopback"), systemImage: "link")
					}
				}
			} footer: {
				Text(.localized("Apple ID signed apps always install over idevice (loopback), whatever is chosen above. Using the local server can make iOS fail with \"iOS couldn't install the app. If a copy is already installed, delete it and try again.\""))
			}
		}
		.onAppear(perform: _applyFocus)
		.onChange(of: _focus) { _ in _applyFocus() }
		.navigationDestination(isPresented: $_showAdvanced) {
			TunnelAdvancedView()
		}
		.onChange(of: _scenePhase) { phase in
			if phase == .active { _refreshConnectionSummary() }
		}
		.onChange(of: _installationMethod) { newValue in
			_refreshConnectionSummary()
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
	var _pairingSummary: String {
		_hasPairingFile ? .localized("Paired") : .localized("Not paired")
	}

	var _loopbackSummary: String {
		_isLoopbackOn ? .localized("On") : .localized("Off")
	}

	func _refreshConnectionSummary() {
		_hasPairingFile = HeartbeatManager.hasAnyPairingFile()
		_isLoopbackOn = LoopbackVPN.isTunnelUp
	}

	/// Settings search lands here for both Server and idevice rows; show the
	/// matching installation method so the searched anchor exists.
	func _applyFocus() {
		_refreshConnectionSummary()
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
