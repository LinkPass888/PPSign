//
//  SignInPromptSheets.swift
//  PPSign
//
//  Global 2FA / team sheets, so silent sign-in from signing or refresh
//  can prompt wherever the user is.
//

import SwiftUI

struct SignInPromptSheets: ViewModifier {
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _code = ""

	func body(content: Content) -> some View {
		content
			.sheet(item: $_engine.twoFactorRequest) { request in
				_twoFactorSheet(request)
					.presentationDetents([.medium])
					.interactiveDismissDisabled()
			}
			.sheet(isPresented: Binding(
				get: { _engine.teamChoices != nil },
				set: { if !$0 { _engine.answerTeam(nil) } }
			)) {
				_teamSheet
					.presentationDetents([.medium])
					.interactiveDismissDisabled()
			}
	}

	private func _twoFactorSheet(_ request: TwoFactorRequest) -> some View {
		NavigationStack {
			Form {
				Section {
					Text(_prompt(request))
						.font(.subheadline)
					if let lastError = request.lastError {
						Text(lastError)
							.font(.footnote)
							.foregroundStyle(.red)
					}
					TextField(.localized("Verification Code"), text: $_code)
						.keyboardType(.numberPad)
						.textContentType(.oneTimeCode)
				}
				if !request.numbers.isEmpty {
					Section(.localized("Send Code To")) {
						ForEach(request.numbers, id: \.id) { number in
							Button("\(number.number) (\(number.pushMode))") {
								_engine.answerTwoFactor(action: number.pushMode, numberID: number.id)
							}
						}
						Button(.localized("Trusted Devices")) {
							_engine.answerTwoFactor(action: "devices")
						}
					}
				}
			}
			.navigationTitle(.localized("Two-Factor Authentication"))
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _engine.cancelPrompts() }
				}
				ToolbarItem(placement: .confirmationAction) {
					Button(.localized("Verify")) {
						let code = _code.trimmingCharacters(in: .whitespaces)
						_code = ""
						_engine.answerTwoFactor(code: code)
					}
					.disabled(_code.trimmingCharacters(in: .whitespaces).isEmpty)
				}
			}
		}
	}

	private func _prompt(_ request: TwoFactorRequest) -> String {
		switch request.method {
		case "sms": return .localized("Enter the code sent by text message.")
		case "voice": return .localized("Enter the code from the phone call.")
		case "choose": return .localized("Choose how to receive a verification code.")
		default: return .localized("Enter the code shown on your trusted devices.")
		}
	}

	private var _teamSheet: some View {
		NavigationStack {
			List(_engine.teamChoices ?? []) { team in
				Button {
					_engine.answerTeam(team.teamID)
				} label: {
					HStack {
						VStack(alignment: .leading, spacing: 2) {
							Text(team.name.isEmpty ? team.teamID : team.name)
								.font(.body.weight(.semibold))
							Text("\(team.teamID) · \(team.kind)")
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
						Spacer()
						Image(systemName: "chevron.right")
							.foregroundStyle(.secondary)
					}
				}
			}
			.navigationTitle(.localized("Choose Team"))
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _engine.answerTeam(nil) }
				}
			}
		}
	}
}

extension View {
	func signInPromptSheets() -> some View {
		modifier(SignInPromptSheets())
	}
}
