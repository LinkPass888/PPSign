//
//  NBMetrics.swift
//  NimbleKit
//
//  Central design tokens (corner radii, spacing) so values aren't copy-pasted
//  across the app. The iOS 26 "Liquid Glass" sizes live here in one place.
//

import SwiftUI

public enum NBRadius {
	/// Large rounded surfaces: sheets, the install card, certificate cells, sheet buttons.
	/// 28 on iOS 26 (Liquid Glass), 12 below.
	public static var large: CGFloat {
		if #available(iOS 26.0, *) { 28 } else { 12 }
	}

	/// List-row card background.
	public static let card: CGFloat = 18

	/// Standard control / inline surface corner.
	public static let medium: CGFloat = 12
}

public enum NBSpacing {
	/// Horizontal spacing inside list rows (icon ↔ text ↔ accessory).
	public static let row: CGFloat = 18

	/// Inset padding for a card-style list row in regular width.
	public static let cellPadding: CGFloat = 12
}

public extension View {
	func adaptiveCard() -> some View { modifier(_AdaptiveCard()) }
}

private struct _AdaptiveCard: ViewModifier {
	@Environment(\.horizontalSizeClass) private var _sizeClass

	func body(content: Content) -> some View {
		if _sizeClass == .compact {
			content
		} else {
			content
				.padding(NBSpacing.cellPadding)
				.background(Color(.quaternarySystemFill), in: RoundedRectangle(cornerRadius: NBRadius.card, style: .continuous))
		}
	}
}
