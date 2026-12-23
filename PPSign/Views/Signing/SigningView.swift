//
//  SigningView.swift
//  PPSign
//
//  Created by samara on 14.04.2025.
//

import SwiftUI
import CoreData
import NimbleViews
import NimbleExtensions

// MARK: - View
struct SigningView: View {
	@Environment(\.dismiss) var dismiss
	@State private var _temporaryOptions: Options = OptionsManager.shared.options
	@State private var _temporaryCertificate: String
	@State private var _identityChoice: SigningIdentityChoice
	@State private var _isAppleIDSignInPresenting = false
	@State private var _isAddingCertificate = false
	@State private var _isSigning = false
	@State private var _isLogPresenting = false
	@State private var _postSignAction: (() -> Void)? = nil
	@State var appIcon: UIImage?
	@AppStorage("PPSign.autoShowSigningLogs") private var _autoShowLogs: Bool = false
	@Environment(\.horizontalSizeClass) private var _sizeClass

	// MARK: Fetch
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: CertificatePair.sortDescriptors,
		animation: .snappy
	) private var certificates: FetchedResults<CertificatePair>
	
	private func _selectedCert() -> CertificatePair? {
		certificates.selected(_temporaryCertificate)
	}

	private func _provisioningIdentifier() -> String? {
		guard
			let cert = _selectedCert(),
			let decoded = Storage.shared.getProvisionFileDecoded(for: cert),
			let appId = decoded.Entitlements?["application-identifier"]?.value as? String
		else {
			return nil
		}

		let bundleId = appId.drop { $0 != "." }.dropFirst()
		guard !bundleId.isEmpty, !bundleId.contains("*") else { return nil }
		return String(bundleId)
	}
	
	var app: AppInfoPresentable
	
	init(app: AppInfoPresentable) {
		self.app = app
		let storedCertificate = UserDefaults.standard.string(forKey: Storage.selectedCertificateKey) ?? ""
		__temporaryCertificate = State(initialValue: storedCertificate)
		// Same bundle ID defaults to the identity it was last signed
		// with, read from the signed records themselves.
		let historyID = app.originalIdentifier ?? app.identifier
		let remembered: SigningIdentityChoice? = Storage.shared.getAllApps()
			.compactMap { $0 as? Signed }
			.filter { signed in
				guard let historyID, let id = signed.originalIdentifier ?? signed.identifier else { return false }
				return id == historyID || id.hasPrefix(historyID + ".") || historyID.hasPrefix(id + ".")
			}
			.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
			.first
			.map { $0.certificate == nil ? .appleID(email: AppleAccountStore.selected?.email ?? "") : .certificate(uuid: storedCertificate.isEmpty ? nil : storedCertificate) }
		// No local record (signed by SideStore/SideInstaller): if the
		// device already has it under our team suffix, it was ID-signed.
		let deviceIDSigned: Bool = {
			guard let historyID,
			      let data = UserDefaults.standard.data(forKey: "PPSign.cachedDeviceApps"),
			      let apps = try? JSONDecoder().decode([RustEngine.SideloadedApp].self, from: data)
			else { return false }
			let teams = AppleAccountStore.accounts.compactMap(\.teamID)
			return apps.contains { app in
				(app.bundleID == historyID || app.bundleID.hasPrefix(historyID + "."))
					&& (teams.contains(where: { app.bundleID.hasSuffix("." + $0) })
						|| (app.teamID.map(teams.contains) ?? false))
			}
		}()
		__identityChoice = State(initialValue: remembered ?? (deviceIDSigned
			? .appleID(email: AppleAccountStore.selected?.email ?? "")
			: .certificate(uuid: storedCertificate.isEmpty ? nil : storedCertificate)))
	}
		
	// MARK: Body
    var body: some View {
		NBNavigationView("", displayMode: .inline) {
			ScrollViewReader { proxy in
				if _sizeClass == .regular {
					HStack(spacing: 0) {
						Form {
							_identity()
							_signBarSpace
						}
						.disabled(_isSigning)
						.overlay { _signBar }
						Form {
							_advanced(proxy)
						}
						.disabled(_isSigning)
					}
				} else {
					Form {
						_identity()
						_advanced(proxy)
						_signBarSpace
					}
					.disabled(_isSigning)
					.overlay { _signBar }
				}
			}
			.toolbar {
				NBToolbarButton(role: .dismiss)
				ToolbarItem(placement: .principal) {
					Image("Glyph")
						.resizable()
						.scaledToFit()
						.frame(height: 38)
						.foregroundStyle(.primary)
				}
				NBToolbarButton(
					.localized("Reset"),
					style: .text,
					placement: .topBarTrailing
				) {
					// Reset drops PPQ protection and every override, back to the app's own identity.
					_temporaryOptions = OptionsManager.shared.options
					_temporaryOptions.resetPerApp(for: app)
					appIcon = nil
				}
				ToolbarItem(placement: .topBarTrailing) {
					SigningPresetsMenu(options: _temporaryOptions, icon: appIcon) { preset in
						_temporaryOptions = preset.options
						appIcon = preset.icon
					}
				}
			}
			.sheet(isPresented: $_isLogPresenting, onDismiss: {
				_postSignAction?()
				_postSignAction = nil
			}) {
				SigningLogView()
					.presentationDetents([.medium, .large])
					.presentationDragIndicator(.visible)
			}
		}
		.onAppear { _temporaryOptions = _temporaryOptions.resolved(for: app) }
		.onDisappear { UIApplication.shared.endEditing() }
    }
}

// MARK: - Extension: View
extension SigningView {
	@ViewBuilder
	private func _identity() -> some View {
		SigningCustomizationView(
			app: app,
			options: $_temporaryOptions,
			appIcon: $appIcon,
			identifierSuggestion: _provisioningIdentifier()
		)
		_cert()
	}

	private func _advanced(_ proxy: ScrollViewProxy) -> some View {
		SigningAdvancedView(
			app: app,
			options: $_temporaryOptions,
			certificate: _selectedCert(),
			scrollProxy: proxy
		)
	}

	private var _signBarSpace: some View {
		Rectangle()
			.foregroundStyle(.clear)
			.frame(height: 30)
			.listRowBackground(EmptyView())
	}

	private var _signBar: some View {
		VStack(spacing: 0) {
			Spacer()
			NBVariableBlurView()
				.frame(height: UIDevice.current.userInterfaceIdiom == .pad ? 60 : 80)
				.rotationEffect(.degrees(180))
				.overlay {
					Button {
						if _isSigning {
							_isLogPresenting = true
						} else {
							_start()
						}
					} label: {
						NBSheetButton(title: .localized(_isSigning ? "Show Logs" : "Start Signing"), style: .prominent)
							.overlay(alignment: .trailing) {
								if _isSigning {
									ProgressView()
										.progressViewStyle(.circular)
										.tint(.white)
										.padding(.trailing, 28)
										.allowsHitTesting(false)
								}
							}
							.padding()
					}
					.buttonStyle(.plain)
					.animation(.smooth, value: _isSigning)
					.offset(y: UIDevice.current.userInterfaceIdiom == .pad ? -20 : -40)
				}
		}
		.ignoresSafeArea(edges: .bottom)
	}

	@ViewBuilder
	private func _cert() -> some View {
		NBSection(.localized("Signing")) {
			Picker(.localized("Sign With"), selection: Binding(
				get: { _identityChoice.isAppleID },
				set: { useAppleID in
					if useAppleID {
						_identityChoice = .appleID(email: AppleAccountStore.selected?.email ?? "")
					} else {
						_identityChoice = .certificate(uuid: _temporaryCertificate.isEmpty ? nil : _temporaryCertificate)
					}
				}
			)) {
				Text(.localized("Apple ID")).tag(true)
				Text(.localized("Certificate")).tag(false)
			}
			.pickerStyle(.segmented)

			if _identityChoice.isAppleID {
				_appleIDRow
			} else if let cert = _selectedCert() {
				NavigationLink {
					CertificatesView(selectedCert: $_temporaryCertificate)
				} label: {
					CertificatesCellView(
						cert: cert
					)
				}
			} else {
				Button {
					_isAddingCertificate = true
				} label: {
					Label(.localized("Add Certificate"), systemImage: "plus.circle")
				}
			}
		}
		.sheet(isPresented: $_isAddingCertificate, onDismiss: {
			if let uuid = certificates.first?.uuid { _temporaryCertificate = uuid }
		}) {
			CertificatesAddView()
				.presentationDetents([.medium])
		}
		.sheet(isPresented: $_isAppleIDSignInPresenting) {
			NavigationStack {
				AppleIDSettingsView()
					.toolbar {
						ToolbarItem(placement: .cancellationAction) {
							Button(.localized("Done")) { _isAppleIDSignInPresenting = false }
						}
					}
			}
		}
	}

	@ViewBuilder
	private var _appleIDRow: some View {
		if let account = RustEngine.shared.signedInAccount ?? AppleAccountStore.selected {
			NavigationLink {
				AppleIDPickerView(selectedEmail: account.email) { picked in
					AppleAccountStore.select(picked)
					_identityChoice = .appleID(email: picked.email)
				}
			} label: {
				HStack {
					Label(account.email, systemImage: "person.crop.circle.fill.badge.checkmark")
						.foregroundStyle(.green)
					Spacer()
					if let teamName = account.teamName {
						Text(teamName)
							.font(.footnote)
							.foregroundStyle(.secondary)
					}
				}
			}
		} else if let account = AppleAccountStore.selected {
			Button {
				_isAppleIDSignInPresenting = true
			} label: {
				Label(String.localized("Sign in as %@", arguments: account.email), systemImage: "person.crop.circle.badge.exclamationmark")
			}
		} else {
			Button {
				_isAppleIDSignInPresenting = true
			} label: {
				Label(.localized("Add Apple ID"), systemImage: "plus.circle")
			}
		}
	}
	
}

// MARK: - Extension: View (import)
extension SigningView {
	private func _start() {
		if _identityChoice.isAppleID {
			_startAppleID()
			return
		}

		guard
			_selectedCert() != nil || _temporaryOptions.signingOption != .default
		else {
			UIAlertController.showAlertWithCancel(
				title: .localized("No Certificate"),
				message: .localized("Import a certificate to start signing."),
				actions: [UIAlertAction(title: .localized("Add Certificate"), style: .default) { _ in
					_isAddingCertificate = true
				}]
			)
			return
		}

		NBHaptic.tap()
		_isSigning = true
		if _autoShowLogs { _isLogPresenting = true }

		FR.signPackageFile(
			app,
			using: _temporaryOptions,
			icon: appIcon,
			certificate: _selectedCert()
		) { result in
			switch result {
			case .failure(let error):
				// Keep the sheet open so the user can fix and retry.
				_isSigning = false
				if error is EscapeScanGate.Cancelled {
					Toast.info(error.localizedDescription, systemImage: "checkmark.shield")
				} else {
					if !SigningLog.shared.hasRecordedFailure {
						SigningLog.shared.recordFailure(error)
					}
					Toast.error(
						.localized("Signing failed: %@", arguments: ErrorSummary.reason(error.localizedDescription)),
						duration: .sticky
					)
				}
			case .success(let signed):
				_isSigning = false
				SigningIdentityStore.record(
					.certificate(uuid: _temporaryCertificate.isEmpty ? nil : _temporaryCertificate),
					for: app.originalIdentifier ?? app.identifier
				)
				Toast.success(.localized("Signed successfully"), systemImage: "checkmark.seal.fill")

				let finish = {
					if
						_temporaryOptions.post_deleteAppAfterSigned,
						!app.isSigned
					{
						Storage.shared.deleteApp(for: app)
					}

					if _temporaryOptions.post_installAppAfterSigned {
						InstallQueue.shared.enqueue(signed)
					}

					dismiss()
				}

				// If the user is watching logs, hold the finish until they close the console.
				if _isLogPresenting {
					_postSignAction = finish
				} else {
					finish()
				}
			}
		}
	}

	private func _startAppleID() {
		guard AppleAccountStore.selected != nil else {
			_isAppleIDSignInPresenting = true
			return
		}

		NBHaptic.tap()
		_isSigning = true
		if _autoShowLogs { _isLogPresenting = true }

		Task {
			do {
				// Session doesn't survive relaunch; sign in silently
				// with the stored account instead of bouncing to the
				// Apple ID page.
				try await RustEngine.shared._ensureSession()
				guard let account = RustEngine.shared.signedInAccount ?? AppleAccountStore.selected else {
					throw RustEngineError(message: .localized("Sign in with your Apple ID first"))
				}
				let signed = try await AppleIDSigner.sign(app, options: _temporaryOptions)
				_isSigning = false
				SigningIdentityStore.record(
					.appleID(email: account.email),
					for: app.originalIdentifier ?? app.identifier
				)
				Toast.success(.localized("Signed successfully"), systemImage: "checkmark.seal.fill")

				let finish = {
					if _temporaryOptions.post_deleteAppAfterSigned, !app.isSigned {
						Storage.shared.deleteApp(for: app)
					}
					if _temporaryOptions.post_installAppAfterSigned {
						InstallQueue.shared.enqueue(signed)
					}
					dismiss()
				}
				if _isLogPresenting {
					_postSignAction = finish
				} else {
					finish()
				}
			} catch {
				_isSigning = false
				// Cancelling the App ID consumption prompt is not a failure.
				if error is AppleIDSignerError { return }
				if !SigningLog.shared.hasRecordedFailure {
					SigningLog.shared.recordFailure(error)
				}
				Toast.error(
					.localized("Signing failed: %@", arguments: ErrorSummary.appleIDFailure(error, appDirectory: Storage.shared.getAppDirectory(for: app))),
					duration: .sticky
				)
			}
		}
	}
}

// MARK: - Apple ID picker (switchable accounts only, like certificates)
struct AppleIDPickerView: View {
	@Environment(\.dismiss) private var dismiss
	let selectedEmail: String
	let onPick: (AppleAccount) -> Void

	var body: some View {
		Form {
			Section {
				ForEach(AppleAccountStore.accounts) { account in
					Button {
						onPick(account)
						dismiss()
					} label: {
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(account.email).foregroundStyle(.primary)
								if let teamName = account.teamName {
									Text(teamName).font(.footnote).foregroundStyle(.secondary)
								}
							}
							Spacer()
							if account.email == selectedEmail {
								Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
							}
						}
					}
				}
			}
		}
		.navigationTitle(.localized("Apple ID"))
	}
}
