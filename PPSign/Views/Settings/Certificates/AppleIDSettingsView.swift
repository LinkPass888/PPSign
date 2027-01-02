//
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
	@State private var _selectedID = AppleAccountStore.selected?.id
	@State private var _isAddingAccount = false
	@State private var _servers = AnisetteServer.bundledDefaults
	@State private var _anisetteURL = AnisetteSettings.url
	@State private var _anisetteAuto = AnisetteSettings.auto
	@State private var _customAnisette = ""
	@State private var _anisetteIsCustom = false
	@State private var _confirmingDelete: AppleAccount?
	@AppStorage(AppIDQuotaPromptMode.storageKey) private var _quotaPromptMode: AppIDQuotaPromptMode = .always

	var body: some View {
		NBList(.localized("Apple ID")) {
			_accountsSection
			_appIDConfirmationSection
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
				NavigationLink {
					AppleIDSignedAppsView()
				} label: {
					Label(.localized("Signed Apps"), systemImage: "checkmark.seal.fill")
				}
				.settingsAnchor(.localized("Signed Apps"))
			} footer: {
				Text(.localized("Certificates and App ID permissions use the selected Apple ID."))
			}
			_anisetteSection
		}
		.dismissableKeyboard()
		.fullScreenCover(isPresented: $_isAddingAccount) {
			AppleIDLoginSheet(servers: _servers) {
				_accounts = AppleAccountStore.accounts
				_selectedID = AppleAccountStore.selected?.id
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
					_engine.forgetCertSession(accountID: account.id)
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
					Image(systemName: "person.crop.circle")
						.font(.title3)
						.foregroundStyle(.secondary)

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

					if _selectedID == account.id {
						Image(systemName: "checkmark")
							.foregroundStyle(Color.accentColor)
					}
				}
				.contentShape(Rectangle())
				.onTapGesture {
					AppleAccountStore.select(account)
					_selectedID = account.id
					_accounts = AppleAccountStore.accounts
				}
				.swipeActions(edge: .trailing) {
					Button {
						_confirmingDelete = account
					} label: {
						Label(.localized("Delete"), systemImage: "trash")
					}
					.tint(.red)
				}
			}
			Button {
				_isAddingAccount = true
			} label: {
				Label(.localized("Add Apple ID"), systemImage: "plus.circle")
			}
		} footer: {
			Text(.localized("Sign and install with your own Apple ID, refreshed every 7 days. Passwords are stored in the Keychain on this device and sent only to Apple when signing in."))
		}
	}

	// MARK: App ID confirmation

	@ViewBuilder
	private var _appIDConfirmationSection: some View {
		NBSection(.localized("App ID Confirmation")) {
			Picker(.localized("Before Apple ID Signing"), selection: $_quotaPromptMode) {
				Text(.localized("Always")).tag(AppIDQuotaPromptMode.always)
				Text(.localized("Only When Consuming App IDs")).tag(AppIDQuotaPromptMode.nonzero)
				Text(.localized("Off")).tag(AppIDQuotaPromptMode.off)
			}
		} footer: {
			Text(.localized("Ask before signing an app with your Apple ID how many App IDs it will consume. Choose whether to still ask when it consumes none, or turn the prompt off entirely."))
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
	@State private var _email = ""
	@FocusState private var _emailFocused: Bool
	@State private var _password = ""
	@State private var _isSigningIn = false
	@State private var _errorMessage: String?
	var servers: [AnisetteServer] = AnisetteServer.bundledDefaults
	var onDone: () -> Void = {}

	var body: some View {
		NavigationStack {
			Form {
				Section {
					TextField(.localized("Apple ID"), text: $_email)
						.focused($_emailFocused)
						.textInputAutocapitalization(.never)
						.autocorrectionDisabled()
						.keyboardType(.emailAddress)
						.textContentType(.username)
						.disabled(_isSigningIn)
					SecureField(.localized("Password"), text: $_password)
						.textContentType(.password)
						.disabled(_isSigningIn)
				} footer: {
					Text(.localized("Passwords are stored in the Keychain on this device and sent only to Apple when signing in."))
				}
			}
			.onAppear { _emailFocused = true }
			.navigationTitle(.localized("Add Apple ID"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _dismiss() }
						.disabled(_isSigningIn)
				}
				ToolbarItem(placement: .confirmationAction) {
					Button {
						_signIn()
					} label: {
						ZStack {
							Text(.localized("Sign In"))
								.opacity(_isSigningIn ? 0 : 1)
							if _isSigningIn {
								ProgressView()
							}
						}
						.fixedSize()
					}
					.appToolbarAction()
					.disabled(!_canSignIn || _isSigningIn)
				}
			}
			.alert(
				.localized("Sign In Failed"),
				isPresented: Binding(
					get: { _errorMessage != nil },
					set: { if !$0 { _errorMessage = nil } }
				)
			) {
				Button(.localized("OK"), role: .cancel) { _errorMessage = nil }
			} message: {
				Text(_errorMessage ?? "")
			}
		}
	}

	private var _canSignIn: Bool {
		!_email.trimmingCharacters(in: .whitespaces).isEmpty && !_password.isEmpty
	}

	private func _signIn() {
		let email = _email.trimmingCharacters(in: .whitespaces)
		let password = _password
		let existingTeamID = AppleAccountStore.accounts.first { $0.id == email.lowercased() }?.teamID
		_isSigningIn = true
		Task {
			do {
				_ = try await RustEngine.shared.signIn(
					email: email,
					password: password,
					teamID: existingTeamID,
					servers: servers
				)
				_password = ""
				_isSigningIn = false
				onDone()
				_dismiss()
			} catch {
				_isSigningIn = false
				_errorMessage = error.localizedDescription
			}
		}
	}
}
