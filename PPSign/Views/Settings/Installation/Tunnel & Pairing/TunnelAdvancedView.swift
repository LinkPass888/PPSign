//
//  TunnelAdvancedView.swift
//  PPSign
//
//  Device address, pushed from the idevice installation page.
//

import SwiftUI
import NimbleViews

struct TunnelAdvancedView: View {
	@AppStorage(DeviceIPSettings.key) private var _deviceIP = DeviceIPSettings.defaultAddress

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
		}
	}
}
