//  Pairing, loopback, and mobile data for idevice installs,
//  formerly the standalone Advanced page.

import SwiftUI
import NimbleViews

struct TunnelView: View {
	@Environment(\.settingsFocus) private var _focus
	@Binding var showAdvanced: Bool
	@AppStorage(LoopbackVPN.mobileDataFallbackKey) private var _serverOnMobileData = true
	@AppStorage(LoopbackVPN.autoConnectKey) private var _autoConnectVPN = true
	@State private var _hasPairingFile = false
	@State private var _hasClassicPairing = false
	@State private var _hasRsdPairing = false
	@State private var _hasOnDevicePairing = false
	@State private var _exportPairingURL: URL?
	@State private var _loopbackStatus = ""
	@State private var _loopbackIsOn = false
	@State private var _directLockdownStatus = ""
	@State private var _directLockdownIsOn = false
	@State private var _isLocalDevVPNInstalled = false

	var body: some View {
		Group {
			_pairingSection
			_loopbackSection

			NBSection(.localized("Mobile Data")) {
				Toggle(.localized("Use Server on Mobile Data"), systemImage: "antenna.radiowaves.left.and.right", isOn: $_serverOnMobileData)
					.settingsAnchor(.localized("Use Server on Mobile Data"))
			} footer: {
				Text(.localized("iOS blocks IDevice installs on cellular. When enabled, PPSign switches to Server instead."))
			}

			Section {
				Button {
					showAdvanced = true
				} label: {
					Label(.localized("Advanced"), systemImage: "slider.horizontal.3")
				}
			} footer: {
				Text(.localized("Set the device loopback IP address."))
			}
		}
		.onAppear {
			_refreshStatus()
			_applyFocus()
		}
		.onChange(of: _focus) { _ in _applyFocus() }
		.onChange(of: _hasOnDevicePairing) { _ in _refreshStatus() }
	}

	// MARK: Pairing

	@ViewBuilder
	private var _pairingSection: some View {
		if #available(iOS 27.0, *) {
			// On-device pairing already shows the paired state; the manual
			// Pairing row below only appears while that section reports unpaired
			// (for example a Classic-only file, which on-device pairing can't see).
			let onDevice = OnDevicePairingSection(hasPairingFile: $_hasOnDevicePairing)
			if _hasOnDevicePairing {
				onDevice.settingsAnchor(.localized("Pairing"))
			} else {
				onDevice
			}
			NBSection(.localized("Pairing File")) {
				if !_hasOnDevicePairing {
					_statusRow(
						title: .localized("Pairing"),
						value: _pairingStatusText,
						isOn: _hasPairingFile
					)
					.settingsAnchor(.localized("Pairing"))
				}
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
				.settingsAnchor(.localized("Pairing"))
				_importPairingButton
				_exportPairingButton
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
				isOn: _loopbackIsOn
			)
			.settingsAnchor(.localized("Loopback"))
			_statusRow(
				title: .localized("Direct Lockdown (No VPN)"),
				value: _directLockdownStatus,
				isOn: _directLockdownIsOn
			)
			.settingsAnchor(.localized("Direct Lockdown (No VPN)"))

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
			.settingsAnchor(.localized("Refresh Status"))
		} footer: {
			Text(.localized("The loopback tunnel routes this device's own address back to itself, so pairing and installation work without a computer. It needs Wi-Fi."))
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
		_refreshLoopbackStatus()
		_refreshDirectLockdownStatus()
	}

	private func _refreshLoopbackStatus() {
		_loopbackStatus = .localized("Checking…")
		Task {
			let connected = await Task.detached(priority: .utility) {
				LoopbackVPN.isConnected
			}.value
			await MainActor.run {
				_loopbackIsOn = connected
				if !connected {
					_loopbackStatus = .localized("Off")
				} else if let carrier = LoopbackVPN.carrierName {
					_loopbackStatus = .localized("On · %@", arguments: carrier)
				} else {
					_loopbackStatus = .localized("On")
				}
			}
		}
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

// MARK: - View extension
private extension TunnelView {
	/// Settings search lands on the subpage for its rows.
	func _applyFocus() {
		guard let focus = _focus else { return }
		let advancedAnchors: [String] = [
			.localized("Device IP")
		]
		if advancedAnchors.contains(focus) {
			showAdvanced = true
		}
	}
}
