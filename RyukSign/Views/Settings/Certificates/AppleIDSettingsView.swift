//
//  AppleIDSettingsView.swift
//  PPSign
//
//  Apple ID signing accounts, backed by the unified Rust engine
//  (SideInstaller by FrizzleM, incorporated under its license).
//

import SwiftUI
import NimbleViews

struct AppleIDSettingsView: View {
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _accounts = AppleAccountStore.accounts
	@State private var _isAddingAccount = false
	@State private var _servers = AnisetteServer.bundledDefaults
	@State private var _anisetteURL = AnisetteSettings.url
	@State private var _anisetteAuto = AnisetteSettings.auto
	@State private var _customAnisette = ""
	@State private var _anisetteIsCustom = false
	@State private var _confirmingDelete: AppleAccount?

	var body: some View {
		NBList(.localized("Apple ID")) {
			_accountsSection
			NBSection(.localized("Developer")) {
				NavigationLink {
					DevCertificatesView()
				} label: {
					Label(.localized("Development Certificates"), systemImage: "checkmark.seal")
				}
				.settingsAnchor(.localized("Development Certificates"))
				NavigationLink {
					AppIDsView()
				} label: {
					Label(.localized("App ID Permissions"), systemImage: "app.badge.checkmark")
				}
				.settingsAnchor(.localized("App ID Permissions"))
			} footer: {
				Text(.localized("Certificates and App ID permissions use the selected Apple ID."))
			}
			_anisetteSection
		}
		.dismissableKeyboard()
		.sheet(isPresented: $_isAddingAccount) {
			AppleIDLoginSheet {
				_accounts = AppleAccountStore.accounts
			}
		}
		.task {
			if let fetched = try? await AnisetteServer.fetchList() {
				_servers = fetched
			}
		}
		.confirmationDialog(
			.localized("Delete Account"),
			isPresented: Binding(
				get: { _confirmingDelete != nil },
				set: { if !$0 { _confirmingDelete = nil } }
			),
			titleVisibility: .visible
		) {
			Button(.localized("Delete Account"), role: .destructive) {
				if let account = _confirmingDelete {
					if _engine.signedInAccount?.id == account.id { _engine.signOut() }
					AppleAccountStore.remove(account)
					_accounts = AppleAccountStore.accounts
				}
				_confirmingDelete = nil
			}
			Button(.localized("Cancel"), role: .cancel) { _confirmingDelete = nil }
		} message: {
			Text(.localized("The saved password and developer session for this Apple ID will be removed from this device."))
		}
	}

	// MARK: Accounts

	@ViewBuilder
	private var _accountsSection: some View {
		NBSection(.localized("Accounts")) {
			if _accounts.isEmpty {
				Text(.localized("No Apple ID saved yet."))
					.font(.footnote)
					.foregroundStyle(.secondary)
			}
			ForEach(_accounts) { account in
				HStack(spacing: 12) {
					Image(systemName: _engine.signedInAccount?.id == account.id
						? "person.crop.circle.fill.badge.checkmark"
						: "person.crop.circle")
						.font(.title3)
						.foregroundStyle(_engine.signedInAccount?.id == account.id ? Color.green : Color.secondary)

					VStack(alignment: .leading, spacing: 2) {
						Text(account.email)
							.font(.body.weight(.semibold))
						if let teamName = account.teamName, let teamID = account.teamID {
							Text("\(teamName) (\(teamID))")
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
					}

					Spacer()

					if AppleAccountStore.selected?.id == account.id {
						Image(systemName: "checkmark")
							.foregroundStyle(Color.accentColor)
					}
				}
				.contentShape(Rectangle())
				.onTapGesture {
					AppleAccountStore.select(account)
					_accounts = AppleAccountStore.accounts
				}
				.swipeActions(edge: .trailing) {
					Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
						_confirmingDelete = account
					}
				}
			}
			Button {
				_isAddingAccount = true
			} label: {
				Label(.localized("Add Apple ID"), systemImage: "plus.circle")
			}
			if let account = _engine.signedInAccount {
				Button(.localized("Sign Out"), role: .destructive) {
					_engine.signOut()
				}
				Label(String.localized("Signed in as %@", arguments: account.email), systemImage: "checkmark.circle.fill")
					.font(.footnote)
					.foregroundStyle(.green)
			}
		} footer: {
			Text(.localized("Sign and install with your own Apple ID, refreshed every 7 days. Passwords are stored in the Keychain on this device and sent only to Apple."))
		}
	}

	// MARK: Anisette

	@ViewBuilder
	private var _anisetteSection: some View {
		NBSection(.localized("Anisette Server")) {
			Picker(.localized("Server"), selection: _anisetteSelection) {
				Text(.localized("Auto")).tag(AnisetteChoice.auto)
				Divider()
				ForEach(_servers) { server in
					Text(server.name).tag(AnisetteChoice.server(server.address))
				}
				Divider()
				Text(.localized("Custom…")).tag(AnisetteChoice.custom)
			}
			if _anisetteAuto {
				Text(String.localized("Starts with %@", arguments: _anisetteName))
					.font(.caption)
					.foregroundStyle(.secondary)
					.lineLimit(1)
					.truncationMode(.middle)
			} else if _anisetteIsCustom {
				TextField(.localized("Server URL"), text: Binding(
					get: { _customAnisette },
					set: { _customAnisette = $0; _useCustomAnisette() }
				))
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
					.keyboardType(.URL)
					.onSubmit { _useCustomAnisette() }
			} else {
				Text(_anisetteURL)
					.font(.caption.monospaced())
					.foregroundStyle(.secondary)
					.lineLimit(1)
					.truncationMode(.middle)
			}
		} footer: {
			Text(_anisetteAuto
				? .localized("Auto starts with the server that signed in last, then tries the others, the ones most likely to work first.")
				: .localized("Only this server is tried. If it fails, so does sign-in: choose Auto to have PPSign try the others."))
		}
	}

	private enum AnisetteChoice: Hashable {
		case auto
		case server(String)
		case custom
	}

	private var _anisetteName: String {
		_servers.first { $0.address == _anisetteURL }?.name ?? _anisetteURL
	}

	private var _anisetteSelection: Binding<AnisetteChoice> {
		Binding(
			get: {
				if _anisetteAuto { return .auto }
				return _anisetteIsCustom ? .custom : .server(_anisetteURL)
			},
			set: { choice in
				switch choice {
				case .auto:
					_anisetteAuto = true
					AnisetteSettings.auto = true
				case .server(let address):
					_anisetteAuto = false
					AnisetteSettings.auto = false
					_anisetteIsCustom = false
					_anisetteURL = address
					AnisetteSettings.url = address
				case .custom:
					_anisetteAuto = false
					AnisetteSettings.auto = false
					_anisetteIsCustom = true
					_customAnisette = _anisetteURL
				}
			}
		)
	}

	private func _useCustomAnisette() {
		let value = _customAnisette.trimmingCharacters(in: .whitespaces)
		guard value.hasPrefix("http") else { return }
		_anisetteURL = value
		AnisetteSettings.url = value
	}

}

// MARK: - Login sheet

/// SideInstaller-style modal sign-in: presented from "Add Apple ID",
/// usable repeatedly to add more accounts.
struct AppleIDLoginSheet: View {
	@Environment(\.dismiss) private var _dismiss
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _email = ""
	@State private var _password = ""
	@State private var _code = ""
	@State private var _servers = AnisetteServer.bundledDefaults
	var onDone: () -> Void = {}

	var body: some View {
		NavigationStack {
			Form {
				Section {
					TextField(.localized("Apple ID"), text: $_email)
						.textInputAutocapitalization(.never)
						.autocorrectionDisabled()
						.keyboardType(.emailAddress)
						.textContentType(.username)
					SecureField(.localized("Password"), text: $_password)
						.textContentType(.password)
				} footer: {
					Text(.localized("Passwords are stored in the Keychain on this device and sent only to Apple."))
				}
				Section {
					Button {
						_signIn()
					} label: {
						HStack {
							Text(.localized("Sign In"))
								.font(.body.weight(.semibold))
							if _engine.isSigningIn { ProgressView() }
						}
						.frame(maxWidth: .infinity)
						.padding(.vertical, 4)
					}
					.buttonStyle(.borderedProminent)
					.tint(.primary)
					.foregroundStyle(Color(.systemBackground))
					.disabled(_engine.isSigningIn
						|| _email.trimmingCharacters(in: .whitespaces).isEmpty
						|| _password.isEmpty)
				}
			}
			.navigationTitle(.localized("Add Apple ID"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _dismiss() }
						.disabled(_engine.isSigningIn)
				}
			}
			.task {
				if let fetched = try? await AnisetteServer.fetchList() {
					_servers = fetched
				}
			}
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
		.presentationDetents([.medium, .large])
	}

	private func _signIn() {
		let email = _email.trimmingCharacters(in: .whitespaces)
		let password = _password
		let teamID = AppleAccountStore.accounts.first { $0.id == email.lowercased() }?.teamID
		Task {
			do {
				_ = try await _engine.signIn(email: email, password: password, teamID: teamID, servers: _servers)
				_password = ""
				Toast.success(.localized("Signed in"))
				onDone()
				_dismiss()
			} catch {
				Toast.error(error.localizedDescription, duration: .sticky)
			}
		}
	}

	// MARK: 2FA / Team sheets

	private func _twoFactorSheet(_ request: TwoFactorRequest) -> some View {
		NavigationStack {
			Form {
				Section {
					Text(_twoFactorPrompt(request))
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

	private func _twoFactorPrompt(_ request: TwoFactorRequest) -> String {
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
