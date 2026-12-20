//
//  GitHubTokenView.swift
//  PPSign
//

import SwiftUI
import NimbleViews

struct GitHubTokenView: View {
	@State private var _token = ""
	@State private var _hasSavedToken = GitHubTokenStore.token != nil

	var body: some View {
		NBList(.localized("GitHub Token")) {
			NBSection(.localized("Personal Access Token")) {
				SecureField(
					_hasSavedToken ? .localized("Token saved — enter a new one to replace it") : .localized("Paste token"),
					text: $_token
				)
				.textInputAutocapitalization(.never)
				.autocorrectionDisabled()

				Button(.localized("Save Token")) {
					if GitHubTokenStore.save(_token) {
						_hasSavedToken = GitHubTokenStore.token != nil
						_token = ""
						Toast.success(.localized("Token saved"))
					} else {
						Toast.error(.localized("Couldn't save the token"), duration: .sticky)
					}
				}
				.disabled(_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

				if _hasSavedToken {
					Button(.localized("Delete Token"), role: .destructive) {
						GitHubTokenStore.delete()
						_hasSavedToken = false
						Toast.success(.localized("Token deleted"))
					}
				}
			} footer: {
				Text(.localized("Used only for GitHub repository sources and update checks. It raises the GitHub API limit from 60 to 5,000 requests per hour and allows private repositories your token can access. Stored in the Keychain on this device."))
			}

			NBSection {
				Link(destination: GitHubTokenStore.createTokenURL) {
					Label(.localized("Create a Token on GitHub"), systemImage: "arrow.up.forward.square")
				}
			} footer: {
				Text(.localized("The link prefills a fine-grained token with only Contents and Metadata read access — the minimum PPSign needs. On GitHub, choose which repositories it can access (all repositories, or only selected ones), then generate and paste it above."))
			}
		}
		.dismissableKeyboard()
	}
}
