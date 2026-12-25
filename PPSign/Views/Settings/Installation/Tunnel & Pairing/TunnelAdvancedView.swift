//
//  TunnelAdvancedView.swift
//  PPSign
//
//  Device address and the WireGuard loopback guide, pushed from
//  the idevice installation page.
//

import SwiftUI
import NimbleViews

struct TunnelAdvancedView: View {
	@AppStorage(DeviceIPSettings.key) private var _deviceIP = DeviceIPSettings.defaultAddress
	@State private var _isLocalDevVPNInstalled = false

	private var _deviceIPIsValid: Bool {
		DeviceIPSettings.isValidIPv4(_deviceIP.trimmingCharacters(in: .whitespacesAndNewlines))
	}

	var body: some View {
		NBList(.localized("Advanced")) {
			NBSection(.localized("Device IP")) {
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

			NBSection(.localized("WireGuard Loopback")) {
				_step(1, .localized("Install WireGuard from the App Store."))
					.settingsAnchor(.localized("WireGuard Loopback"))
				_step(2, .localized("Add a loopback tunnel: in WireGuard, tap + and create a tunnel whose peer routes %@/32 back to this device, or import a loopback configuration file.", arguments: DeviceIPSettings.current))
				_step(3, .localized("Turn the tunnel on. The Loopback status above should switch to On."))
				_step(4, .localized("Keep Wi-Fi on while pairing, installing, or refreshing. Pure cellular and this device's own hotspot do not work."))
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
			} footer: {
				Text(.localized("LocalDevVPN sets the same tunnel up automatically; WireGuard is the manual alternative."))
			}
		}
		.onAppear {
			_isLocalDevVPNInstalled = LoopbackVPN.isAppInstalled
		}
	}
}

// MARK: - View extension
private extension TunnelAdvancedView {
	func _step(_ number: Int, _ text: String) -> some View {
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
}
