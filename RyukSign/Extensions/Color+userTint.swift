//
//  Color+userTint.swift
//  RyukSign
//
//  Created by Ryuk on 24.08.2026.
//

import SwiftUI
import UIKit
import Foundation
import AltSourceKit

extension Color {
	static let defaultUserTintHex = "#B496DC"

	static var userTint: Color {
		Color(hex: UserDefaults.standard.string(forKey: "Feather.userTintColor") ?? defaultUserTintHex)
	}

	/// Solid fill for prominent buttons, tinted capsules and other filled controls.
	///
	/// Derived from `userTint` with its brightness pulled down until white text
	/// clears WCAG AA (≥ 4.6:1), so a light theme choice such as the default
	/// `#B496DC` can never end up as white text on a pale purple fill. Hue and
	/// saturation are kept, so the fill still reads as the user's theme color.
	static var userTintProminent: Color {
		Color(uiColor: UIColor(userTint).adjustedForContrast(against: .white))
	}

	/// Foreground paired with `userTintProminent` and `userTintDeep`.
	static var userTintOnProminent: Color {
		.white
	}

	/// Darker sibling of the user's tint for secondary states. Always clears
	/// white-text contrast, matching `userTintProminent`.
	static var userTintDeep: Color {
		Color(uiColor: UIColor(userTint).darkened())
	}

	/// Tint for text and icons drawn directly on system surfaces. Resolves
	/// darker on light backgrounds and lighter on dark ones, so it stays
	/// readable in both appearances while keeping the chosen hue.
	static var userTintText: Color {
		let base = UIColor(userTint)
		return Color(uiColor: UIColor { traits in
			if traits.userInterfaceStyle == .dark {
				return base.adjustedForContrast(against: .black, minimum: 7)
			}
			return base.adjustedForContrast(against: .white)
		})
	}
}

extension UIColor {
	/// WCAG 2.x relative luminance (0...1) of the sRGB color.
	var relativeLuminance: CGFloat {
		var red: CGFloat = 0
		var green: CGFloat = 0
		var blue: CGFloat = 0
		var alpha: CGFloat = 0
		if !getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
			var white: CGFloat = 0
			if getWhite(&white, alpha: &alpha) {
				red = white
				green = white
				blue = white
			}
		}

		func linear(_ component: CGFloat) -> CGFloat {
			component <= 0.03928
				? component / 12.92
				: CGFloat(Foundation.pow(Double((component + 0.055) / 1.055), 2.4))
		}

		return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
	}

	/// WCAG contrast ratio between two opaque colors (1...21).
	func contrastRatio(with other: UIColor) -> CGFloat {
		let first = relativeLuminance
		let second = other.relativeLuminance
		return (max(first, second) + 0.05) / (min(first, second) + 0.05)
	}

	/// Returns `self` unchanged when it already clears `minimum` contrast against
	/// `foreground`; otherwise keeps hue and saturation and walks brightness down
	/// (for light foregrounds) or up (for dark ones) until it does.
	func adjustedForContrast(against foreground: UIColor = .white, minimum: CGFloat = 4.6) -> UIColor {
		if contrastRatio(with: foreground) >= minimum {
			return self
		}

		var hue: CGFloat = 0
		var saturation: CGFloat = 0
		var brightness: CGFloat = 0
		var alpha: CGFloat = 0
		guard getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
			return self
		}

		let step: CGFloat = foreground.relativeLuminance > 0.5 ? -0.05 : 0.03
		var value = brightness
		for _ in 0..<80 {
			value = min(max(value + step, 0), 1)
			let candidate = UIColor(hue: hue, saturation: saturation, brightness: value, alpha: alpha)
			if candidate.contrastRatio(with: foreground) >= minimum {
				return candidate
			}
		}
		return foreground.relativeLuminance > 0.5 ? .black : .white
	}

	/// Darker sibling that always clears white-text contrast.
	func darkened() -> UIColor {
		adjustedForContrast(against: .white)
	}
}
