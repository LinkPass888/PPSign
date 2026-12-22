//
//  Color+userTint.swift
//  PPSign
//
//  Created by Ryuk on 24.08.2026.
//

import SwiftUI
import Foundation
import AltSourceKit

extension Color {
	static let defaultUserTintHex = "#B496DC"

	static var userTint: Color {
		Color(hex: UserDefaults.standard.string(forKey: "Feather.userTintColor") ?? defaultUserTintHex)
	}

	/// Solid fill for prominent buttons, tinted capsules and other filled controls.
	static var userTintProminent: Color {
		userTint
	}

	/// Foreground paired with `userTintProminent` and `userTintDeep`.
	static var userTintOnProminent: Color {
		.white
	}

	/// Darker sibling of the user's tint for secondary states.
	static var userTintDeep: Color {
		userTint
	}

	/// Tint for text and icons drawn directly on system surfaces.
	static var userTintText: Color {
		userTint
	}
}
