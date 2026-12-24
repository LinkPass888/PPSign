//
//  AdvancedSettingsView.swift
//  PPSign
//
//  Pairing, loopback, and the device IP, mirroring SideInstaller's
//  Loopback and Advanced settings.
//

import SwiftUI
import NimbleViews

struct AdvancedSettingsView: View {
	@AppStorage(DeviceIPSettings.key) private var _deviceIP = DeviceIPSettings.defaultAddress
	@AppStorage(LoopbackVPN.autoConnectKey) private var _autoConnectVPN = true
	@State private var _hasPairingFile = false
	@State private var _hasClassicPairing = false
	@State private var _hasRsdPairing = false
	@State private var _hasOnDevicePairing = false
	@State private var _exportPairingURL: URL?
	@State private var _loopbackStatus = ""
	@State private var _directLockdownStatus = ""
	@State private var _directLockdownIsOn = false
	@State private var _isLocalDevVPNInstalled = false
	@State private var _showWireGuardGuide = false

	private var _deviceIPIsValid: Bool {
		DeviceIPSettings.isValidIPv4(_deviceIP.trimmingCharacters(in: .whitespacesAndNewlines))
	}

	var body: some View {
		NBList(.localized("Advanced")) {
			_pairingSection
			_loopbackSection
			_deviceIPSection
		}
		.onAppear(perform: _refreshStatus)
		.onChange(of: _hasOnDevicePairing) { _, _ in _refreshStatus() }
		.sheet(isPresented: $_showWireGuardGuide) {
			NavigationStack {
				_wireGuardGuide
					.navigationTitle(.localized("Set up Loopback"))
					.navigationBarTitleDisplayMode(.inline)
					.toolbar {
						ToolbarItem(placement: .cancellationAction) {
							Button(.localized("Done")) { _showWireGuardGuide = false }
						}
					}
			}
		}
	}

	// MARK: Pairing

	@ViewBuilder
	private var _pairingSection: some View {
		if #available(iOS 27.0, *) {
			OnDevicePairingSection(hasPairingFile: $_hasOnDevicePairing)
			NBSection(.localized("Pairing File")) {
				_statusRow(
					title: .localized("Pairing"),
					value: _pairingStatusText,
					isOn: _hasPairingFile
				)
				_importPairingButton
				_exportPairingButton
			} footer: {
				Text(.localized("Or import a pairing file made on a computer."))
			}
		} else {
			NBSection(.localized("Pairing")) {
				_statusRow(
					title: .localized("Pairing"),
					value: _pairingStatusText,
					isOn: _hasPairingFile
				)
				_importPairingButton
				_exportPairingButton
				.settingsAnchor(.localized("Pairing"))
			} footer: {
				Text(.localized("Pairing lets PPSign talk to this device over the loopback tunnel, like a computer would."))
			}
		}
	}

	private var _pairingStatusText: String {
		if _hasClassicPairing && _hasRsdPairing { return .localized("Paired (Classic + RP)") }
		if _hasClassicPairing { return .localized("Paired (Classic only)") }
		if _hasRsdPairing { return .localized("Paired (RP only)") }
		return .localized("Not paired")
	}

	// MARK: Loopback

	@ViewBuilder
	private var _loopbackSection: some View {
		NBSection(.localized("Loopback")) {
			_statusRow(
				title: .localized("Loopback"),
				value: _loopbackStatus,
				isOn: LoopbackVPN.isTunnelUp
			)
			.settingsAnchor(.localized("Loopback"))
			_statusRow(
				title: .localized("Direct Lockdown (No VPN)"),
				value: _directLockdownStatus,
				isOn: _directLockdownIsOn
			)
			.settingsAnchor(.localized("Direct Lockdown (No VPN)"))

			Button {
				_showWireGuardGuide = true
			} label: {
				Label(.localized("Set up Loopback"), systemImage: "link")
			}

			if _isLocalDevVPNInstalled {
				Toggle(.localized("Start LocalDevVPN when needed"), systemImage: "network", isOn: $_autoConnectVPN)
					.settingsAnchor(.localized("Start LocalDevVPN when needed"))
				Button {
					LoopbackVPN.connect()
				} label: {
					Label(.localized("Start LocalDevVPN now"), systemImage: "bolt.horizontal.circle")
				}
			} else {
				Button {
					UIApplication.open(LoopbackVPN.appStoreURL)
				} label: {
					Label(.localized("Download LocalDevVPN"), systemImage: "arrow.down.app")
				}
			}

			Button {
				_refreshStatus()
			} label: {
				Label(.localized("Refresh Status"), systemImage: "arrow.clockwise")
			}
		} footer: {
			Text(.localized("The loopback tunnel routes this device's own address back to itself, so pairing and installation work without a computer. It needs Wi-Fi."))
		}
	}

	// MARK: Device IP

	@ViewBuilder
	private var _deviceIPSection: some View {
		NBSection(.localized("Advanced")) {
			HStack {
				Text(.localized("Device IP"))
				Spacer()
				TextField(DeviceIPSettings.defaultAddress, text: $_deviceIP)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
					.keyboardType(.numbersAndPunctuation)
					.multilineTextAlignment(.trailing)
					.foregroundStyle(_deviceIPIsValid ? Color.secondary : Color.red)
					.frame(maxWidth: 160)
			}
			.settingsAnchor(.localized("Device IP"))

			if _deviceIP != DeviceIPSettings.defaultAddress {
				Button(.localized("Reset to Default"), systemImage: "arrow.counterclockwise") {
					_deviceIP = DeviceIPSettings.defaultAddress
				}
			}
		} footer: {
			Text(verbatim: _deviceIPIsValid
				? .localized("The loopback address of this device. Pairing, heartbeat, and installation connect to it. Leave it at %@ unless your tunnel uses another address.", arguments: DeviceIPSettings.defaultAddress)
				: .localized("That is not a valid IPv4 address; %@ is used instead.", arguments: DeviceIPSettings.defaultAddress))
		}
	}

	@ViewBuilder
	private var _importPairingButton: some View {
		Button(.localized("Import Pairing File"), systemImage: "square.and.arrow.down") {
			DocumentPicker.open([.xmlPropertyList, .plist, .mobiledevicepairing], folder: .pairing) { urls in
				guard let url = urls.first else { return }
				let result = FR.movePairing(url)
				_refreshStatus()
				switch result {
				case .classic:
					Toast.success(.localized("Classic pairing file imported"), systemImage: "checkmark.seal.fill")
				case .rsd:
					Toast.success(.localized("RP pairing file imported"), systemImage: "checkmark.seal.fill")
				case .both:
					Toast.success(.localized("Pairing file imported to both slots"), systemImage: "checkmark.seal.fill")
				case .unrecognized:
					Toast.error(.localized("Unrecognized pairing file"), duration: .long)
				case .failed:
					Toast.error(.localized("Couldn't save the pairing file"), duration: .sticky)
				}
			}
		}
	}

	@ViewBuilder
	private var _exportPairingButton: some View {
		if let url = _exportPairingURL {
			ShareLink(item: url) {
				Label(.localized("Export Pairing File"), systemImage: "square.and.arrow.up")
			}
		}
	}

	// MARK: WireGuard guide

	@ViewBuilder
	private var _wireGuardGuide: some View {
		List {
			NBSection(.localized("WireGuard Loopback")) {
				_step(1, .localized("Install WireGuard from the App Store."))
				_step(2, .localized("Add a loopback tunnel: in WireGuard, tap + and create a tunnel whose peer routes %@/32 back to this device, or import a loopback configuration file.", arguments: DeviceIPSettings.current))
				_step(3, .localized("Turn the tunnel on. The Loopback status above should switch to On."))
				_step(4, .localized("Keep Wi-Fi on while pairing, installing, or refreshing. Pure cellular and this device's own hotspot do not work."))
			} footer: {
				Text(.localized("LocalDevVPN sets the same tunnel up automatically; WireGuard is the manual alternative."))
			}

			Section {
				Button {
					UIApplication.open("https://apps.apple.com/app/id1441195209")
				} label: {
					Label(.localized("Get WireGuard"), systemImage: "arrow.down.app")
				}
				if _isLocalDevVPNInstalled {
					Button {
						LoopbackVPN.connect()
					} label: {
						Label(.localized("Start LocalDevVPN now"), systemImage: "bolt.horizontal.circle")
					}
				}
			}
		}
		.listStyle(.insetGrouped)
	}

	private func _step(_ number: Int, _ text: String) -> some View {
		HStack(alignment: .top, spacing: 12) {
			Text("\(number)")
				.font(.footnote.weight(.bold))
				.foregroundStyle(.white)
				.frame(width: 22, height: 22)
				.background(Color.accentColor, in: Circle())
			Text(text)
				.font(.subheadline)
				.fixedSize(horizontal: false, vertical: true)
		}
		.padding(.vertical, 2)
	}

	private func _statusRow(title: String, value: String, isOn: Bool) -> some View {
		HStack(spacing: 12) {
			Image(systemName: isOn ? "checkmark.circle.fill" : "circle.dashed")
				.foregroundStyle(isOn ? Color.green : Color.secondary)
			Text(title)
			Spacer()
			Text(value)
				.foregroundStyle(.secondary)
		}
	}

	private func _refreshStatus() {
		let hasClassic = HeartbeatManager.hasClassicPairingFile()
		let hasRsd = HeartbeatManager.hasRsdPairingFile()
		_hasClassicPairing = hasClassic
		_hasRsdPairing = hasRsd
		_hasPairingFile = hasClassic || hasRsd
		_hasOnDevicePairing = hasRsd
		_exportPairingURL = HeartbeatManager.exportPairingPath().map { URL(fileURLWithPath: $0) }
		_isLocalDevVPNInstalled = LoopbackVPN.isAppInstalled
		if let carrier = LoopbackVPN.carrierName {
			_loopbackStatus = .localized("On · %@", arguments: carrier)
		} else {
			_loopbackStatus = .localized("Off")
		}
		_refreshDirectLockdownStatus()
	}

	private func _refreshDirectLockdownStatus() {
		_directLockdownStatus = .localized("Checking…")
		Task {
			let status = await Task.detached(priority: .utility) {
				Self._directLockdownStatus()
			}.value
			await MainActor.run {
				_directLockdownIsOn = status.isOn
				_directLockdownStatus = status.text
			}
		}
	}

	private nonisolated static func _directLockdownStatus() -> (isOn: Bool, text: String) {
		guard HeartbeatManager.hasClassicPairingFile() else {
			return (false, .localized("No Classic pairing file"))
		}
		let result = DirectLockdownTransport.probe()
		if result.isReachable {
			return (true, .localized("On · %@", arguments: result.interfaceName ?? ""))
		}
		if result.interfaceName == nil {
			return (false, .localized("No available network interface"))
		}
		return (false, .localized("Not reachable"))
	}
}
