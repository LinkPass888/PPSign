//
//  AppButtons.swift
//  RyukSign
//
//  Shared action button styles. Every prominent and secondary button in the
//  app funnels through these so fill, foreground, shape, press feedback and
//  disabled treatment stay consistent — no per-screen `.tint(.primary)` or
//  system-blue one-offs.
//

import SwiftUI

// MARK: - Prominent (primary action)

/// Filled primary button: solid `userTintProminent` fill with white text.
///
/// The fill is a plain solid color rather than a material, so it stays the same
/// color while a sheet resizes or the keyboard changes detents. The disabled
/// state swaps to a solid neutral fill with secondary text instead of dimming
/// the tint through alpha.
struct AppProminentButtonStyle: ButtonStyle {
	@Environment(\.isEnabled) private var _isEnabled

	var height: CGFloat = 50
	var cornerRadius: CGFloat = 14
	var horizontalPadding: CGFloat = 20

	init(height: CGFloat = 50, cornerRadius: CGFloat = 14, horizontalPadding: CGFloat = 20) {
		self.height = height
		self.cornerRadius = cornerRadius
		self.horizontalPadding = horizontalPadding
	}

	func makeBody(configuration: Configuration) -> some View {
		let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
		return configuration.label
			.font(.body.weight(.semibold))
			.lineLimit(1)
			.minimumScaleFactor(0.8)
			.foregroundStyle(_isEnabled ? Color.userTintOnProminent : Color.secondary)
			.padding(.horizontal, horizontalPadding)
			.frame(minHeight: height)
			.background(_isEnabled ? Color.userTintProminent : Color(uiColor: .systemGray5))
			.clipShape(shape)
			.contentShape(shape)
			.scaleEffect(configuration.isPressed ? 0.97 : 1)
			.opacity(configuration.isPressed ? 0.9 : 1)
			.animation(.easeOut(duration: 0.15), value: configuration.isPressed)
			.animation(.easeOut(duration: 0.2), value: _isEnabled)
	}
}

// MARK: - Secondary

/// Neutral companion to `AppProminentButtonStyle` for cancel / alternate
/// actions. Same geometry and press feedback, filled with the system fill.
struct AppSecondaryButtonStyle: ButtonStyle {
	@Environment(\.isEnabled) private var _isEnabled

	var height: CGFloat = 50
	var cornerRadius: CGFloat = 14
	var horizontalPadding: CGFloat = 20
	var foregroundColor: Color = .primary

	init(
		height: CGFloat = 50,
		cornerRadius: CGFloat = 14,
		horizontalPadding: CGFloat = 20,
		foregroundColor: Color = .primary
	) {
		self.height = height
		self.cornerRadius = cornerRadius
		self.horizontalPadding = horizontalPadding
		self.foregroundColor = foregroundColor
	}

	func makeBody(configuration: Configuration) -> some View {
		let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
		return configuration.label
			.font(.body.weight(.semibold))
			.lineLimit(1)
			.minimumScaleFactor(0.8)
			.foregroundStyle(_isEnabled ? foregroundColor : Color.secondary)
			.padding(.horizontal, horizontalPadding)
			.frame(minHeight: height)
			.background(Color(uiColor: .quaternarySystemFill))
			.clipShape(shape)
			.contentShape(shape)
			.scaleEffect(configuration.isPressed ? 0.97 : 1)
			.opacity(configuration.isPressed ? 0.9 : 1)
			.animation(.easeOut(duration: 0.15), value: configuration.isPressed)
			.animation(.easeOut(duration: 0.2), value: _isEnabled)
	}
}

// MARK: - Shorthand

extension ButtonStyle where Self == AppProminentButtonStyle {
	static var appProminent: Self {
		AppProminentButtonStyle()
	}

	static func appProminent(
		height: CGFloat = 50,
		cornerRadius: CGFloat = 14,
		horizontalPadding: CGFloat = 20
	) -> Self {
		AppProminentButtonStyle(
			height: height,
			cornerRadius: cornerRadius,
			horizontalPadding: horizontalPadding
		)
	}
}

extension ButtonStyle where Self == AppSecondaryButtonStyle {
	static var appSecondary: Self {
		AppSecondaryButtonStyle()
	}

	static func appSecondary(
		height: CGFloat = 50,
		cornerRadius: CGFloat = 14,
		horizontalPadding: CGFloat = 20,
		foregroundColor: Color = .primary
	) -> Self {
		AppSecondaryButtonStyle(
			height: height,
			cornerRadius: cornerRadius,
			horizontalPadding: horizontalPadding,
			foregroundColor: foregroundColor
		)
	}
}

// MARK: - Toolbar actions

extension View {
	/// Standard weight and contrast-safe tint for toolbar confirmation actions
	/// (`.confirmationAction` / `.cancellationAction`). On iOS 26 the system
	/// renders confirmation actions as a tinted capsule with a white label;
	/// `userTintProminent` is dark enough for that label in both appearances,
	/// and still reads as tinted text on older systems.
	func appToolbarAction() -> some View {
		self
			.tint(Color.userTintProminent)
			.fontWeight(.semibold)
	}
}
