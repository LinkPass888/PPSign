//
//  BackupComponentsView.swift
//  PPSign
//
//  Created by Ryuk
//

import SwiftUI
import NimbleViews

// MARK: - View
struct BackupComponentsView: View {
	@Environment(\.dismiss) private var dismiss

	let title: String
	let confirmTitle: String
	let available: BackupComponents
	var counts: [BackupComponents: Int] = [:]
	var detail: String?
	let footer: String
	var passwordFooter: String?
	var hasCredentials: Bool = false
	let onConfirm: (BackupComponents, String) -> Void

	@State private var _selection: BackupComponents
	@State private var _password = ""
	@State private var _showNoPasswordWarning = false

	init(
		title: String,
		confirmTitle: String,
		available: BackupComponents,
		counts: [BackupComponents: Int] = [:],
		detail: String? = nil,
		footer: String,
		passwordFooter: String? = nil,
		hasCredentials: Bool = false,
		onConfirm: @escaping (BackupComponents, String) -> Void
	) {
		self.title = title
		self.confirmTitle = confirmTitle
		self.available = available
		self.counts = counts
		self.detail = detail
		self.footer = footer
		self.passwordFooter = passwordFooter
		self.hasCredentials = hasCredentials
		self.onConfirm = onConfirm
		__selection = State(initialValue: available)
	}

	// MARK: Body
	var body: some View {
		NBNavigationView(title, displayMode: .inline) {
			Form {
				NBSection(.localized("Include")) {
					ForEach(BackupComponents.ordered.filter { available.contains($0) }, id: \.rawValue) { component in
						Toggle(isOn: _binding(component)) {
							HStack {
								Label(component.title, systemImage: component.icon)
								Spacer()
								if let count = counts[component] {
									Text(verbatim: "\(count)")
										.foregroundStyle(.secondary)
								}
							}
						}
					}

					Button(.localized("Select All")) {
						_selection = available
					}
					.disabled(_selection == available)
				} footer: {
					VStack(alignment: .leading, spacing: 6) {
						if let detail {
							Text(verbatim: detail)
						}
						Text(footer)
					}
				}

				if let passwordFooter {
					NBSection(.localized("Password")) {
						SecureField(.localized("Password"), text: $_password)
					} footer: {
						Text(passwordFooter)
					}
				}
			}
			.dismissableKeyboard()
			.toolbar {
				NBToolbarButton(role: .cancel)

				NBToolbarButton(
					confirmTitle,
					style: .text,
					placement: .confirmationAction,
					isDisabled: _selection.isEmpty
				) {
					if passwordFooter != nil && _password.isEmpty && hasCredentials && _selection.contains(.accounts) {
						_showNoPasswordWarning = true
					} else {
						onConfirm(_selection, _password)
						dismiss()
					}
				}
			}
		}
		.alert(.localized("No Password Set"), isPresented: $_showNoPasswordWarning) {
			Button(.localized("Set Password"), role: .cancel) {}
			Button(.localized("Create Anyway"), role: .destructive) {
				onConfirm(_selection, _password)
				dismiss()
			}
		} message: {
			Text(.localized("This backup includes certificates and account credentials. Without a password, anyone with the file can read them."))
		}
	}

	private func _binding(_ component: BackupComponents) -> Binding<Bool> {
		Binding(
			get: { _selection.contains(component) },
			set: { isOn in
				if isOn { _selection.insert(component) } else { _selection.remove(component) }
			}
		)
	}
}
