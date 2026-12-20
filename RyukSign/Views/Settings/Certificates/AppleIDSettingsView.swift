//
//  AppleIDSettingsView.swift
//  PPSign
//

import SwiftUI
import NimbleViews

struct AppleIDSettingsView: View {
	var body: some View {
		NBList(.localized("Apple ID")) {
			NBSection(.localized("Apple ID Signing")) {
				Label(.localized("Sign and install with your own Apple ID, refreshed every 7 days."), systemImage: "person.crop.circle.badge.checkmark")
					.fixedSize(horizontal: false, vertical: true)
			} footer: {
				Text(.localized("In development. Certificate signing remains available."))
			}
		}
	}
}
