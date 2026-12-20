//
//  PairingActivityAttributes.swift
//  PPSign
//
//  Live Activity attributes for on-device pairing, modeled on
//  SideInstaller by FrizzleM. Compiled into the app and the widget
//  extension.
//

import Foundation
import ActivityKit

#if !targetEnvironment(macCatalyst)
struct PairingActivityAttributes: ActivityAttributes {
	public struct ContentState: Codable, Hashable {
		enum Stage: Codable, Hashable {
			case waiting
			case code(String)
			case paired
		}

		var stage: Stage
		/// Copy for `stage`, already localized by the app; the extension
		/// has neither the app's strings nor its language setting.
		var title: String
		var detail: String
	}
}
#endif
