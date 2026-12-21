//
//  GitHubTokenView.swift
//  PPSign
//

import SwiftUI
import NimbleViews

struct GitHubTokenView: View {
	@State private var _input = ""
	@State private var _hasSavedToken = GitHubTokenStore.token != nil
	@State private var _isVerifying = false
	@State private var _status: String?
	@State private var _confirmingDelete = false
	@FocusState private var _fieldFocused: Bool

	private var _trimmedInput: String {
		_input.trimmingCharacters(in: .whitespacesAndNewlines)
	}

	var body: some View {
		NBList(.localized("GitHub Token")) {
			_statusSection
			_pasteSection
			_createSection
		}
		.dismissableKeyboard()
		.confirmationDialog(
			.localized("Delete Token"),
			isPresented: $_confirmingDelete,
			titleVisibility: .visible
		) {
			Button(.localized("Delete Token"), role: .destructive) {
				GitHubTokenStore.delete()
				_hasSavedToken = false
				_status = nil
				Toast.success(.localized("Token deleted"))
			}
			Button(.localized("Cancel"), role: .cancel) {}
		} message: {
			Text(.localized("GitHub sources will fall back to the anonymous limit of 60 requests per hour."))
		}
	}

	// MARK: Status

	@ViewBuilder
	private var _statusSection: some View {
		NBSection(.localized("Status")) {
			HStack(spacing: 12) {
				Image(systemName: _hasSavedToken ? "key.fill" : "key.slash")
					.font(.title3)
					.foregroundStyle(_hasSavedToken ? Color.green : Color.secondary)
					.frame(width: 32)

				VStack(alignment: .leading, spacing: 2) {
					Text(_hasSavedToken ? .localized("Token saved") : .localized("No token"))
						.font(.body.weight(.semibold))
					Text(_status ?? (_hasSavedToken
						? .localized("Stored in the Keychain on this device.")
						: .localized("Anonymous limit: 60 GitHub requests per hour.")))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}

				Spacer()

				if _isVerifying {
					ProgressView()
				}
			}
			.padding(.vertical, 4)

			if _hasSavedToken {
				Button {
					_verify()
				} label: {
					Label(.localized("Verify Token"), systemImage: "checkmark.shield")
				}
				.disabled(_isVerifying)

				Button(role: .destructive) {
					_confirmingDelete = true
				} label: {
					Label(.localized("Delete Token"), systemImage: "trash")
				}
			}
		}
	}

	// MARK: Paste & save

	@ViewBuilder
	private var _pasteSection: some View {
		NBSection(_hasSavedToken ? .localized("Replace Token") : .localized("Add Token")) {
			HStack(spacing: 8) {
				SecureField(.localized("Paste token"), text: $_input)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
					.focused($_fieldFocused)
					.submitLabel(.done)
					.onSubmit(_save)

				if !_input.isEmpty {
					Button {
						_input = ""
					} label: {
						Image(systemName: "xmark.circle.fill")
							.foregroundStyle(.secondary)
					}
					.buttonStyle(.plain)
				}

				Button {
					if let pasted = UIPasteboard.general.string {
						_input = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
					}
				} label: {
					Label(.localized("Paste"), systemImage: "doc.on.clipboard")
						.labelStyle(.iconOnly)
				}
				.buttonStyle(.plain)
			}

			Button {
				_save()
			} label: {
				Text(.localized("Save Token"))
					.frame(maxWidth: .infinity)
			}
			.buttonStyle(.appProminent)
			.disabled(_trimmedInput.isEmpty)
			.listRowBackground(Color.clear)
			.listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
			.listRowSeparator(.hidden)
		} footer: {
			Text(.localized("Used only for GitHub repository sources and update checks. It raises the GitHub API limit from 60 to 5,000 requests per hour and allows private repositories your token can access."))
		}
	}

	// MARK: Create

	@ViewBuilder
	private var _createSection: some View {
		NBSection(.localized("Create a Token")) {
			_step(1, .localized("Open the prefilled creation page. Name, expiry, and the minimum Contents and Metadata read permissions are already set."))
			_step(2, .localized("Under Repository access, choose Public repositories. The page defaults to all of your repositories; PPSign does not need that. Public access already covers every public source and the higher rate limit."))
			_step(3, .localized("Only if you add private repositories, choose Only select repositories and pick those instead."))
			_step(4, .localized("Generate the token, copy it, and paste it above."))

			Link(destination: GitHubTokenStore.createTokenURL) {
				Label(.localized("Create a Token on GitHub"), systemImage: "arrow.up.forward.square")
					.font(.body.weight(.semibold))
			}
		}
	}

	private func _step(_ number: Int, _ text: String) -> some View {
		HStack(alignment: .top, spacing: 12) {
			Text("\(number)")
				.font(.footnote.weight(.bold))
				.foregroundStyle(Color.userTintOnProminent)
				.frame(width: 22, height: 22)
				.background(Color.userTintProminent, in: Circle())

			Text(text)
				.font(.subheadline)
				.fixedSize(horizontal: false, vertical: true)
		}
		.padding(.vertical, 2)
	}

	// MARK: Actions

	private func _save() {
		guard !_trimmedInput.isEmpty else { return }
		if GitHubTokenStore.save(_trimmedInput) {
			_hasSavedToken = GitHubTokenStore.token != nil
			_input = ""
			_fieldFocused = false
			Toast.success(.localized("Token saved"))
			_verify()
		} else {
			Toast.error(.localized("Couldn't save the token"), duration: .sticky)
		}
	}

	private func _verify() {
		_isVerifying = true
		Task {
			let result = await GitHubTokenStore.verify()
			await MainActor.run {
				_isVerifying = false
				switch result {
				case .success(let info):
					_status = .localized("Signed in as %@ · %lld requests left this hour", arguments: info.login, info.remaining)
				case .failure(let error):
					_status = error.localizedDescription
				}
			}
		}
	}
}
