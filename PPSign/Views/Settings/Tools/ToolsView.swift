//  JIT, development certificates, and App ID capabilities,
//  backed by the Rust engine.

import SwiftUI
import NimbleViews
import SideInstallerFFI

// MARK: - JIT

/// Last filtered list shown in `JITView`, so it appears instantly on reopen
/// while a fresh scan runs in the background.
private enum _JITAppCache {
	private static let _key = "PPSign.cachedJITApps"
	private static var _memory: [RustEngine.SideloadedApp]?

	static func load() -> [RustEngine.SideloadedApp] {
		if let cached = _memory { return cached }
		guard let data = UserDefaults.standard.data(forKey: _key),
		      let apps = try? JSONDecoder().decode([RustEngine.SideloadedApp].self, from: data)
		else { return [] }
		_memory = apps
		return apps
	}

	static func save(_ apps: [RustEngine.SideloadedApp]) {
		_memory = apps
		UserDefaults.standard.set(try? JSONEncoder().encode(apps), forKey: _key)
	}
}

struct JITView: View {
	@State private var _apps: [RustEngine.SideloadedApp] = _JITAppCache.load()
	@State private var _isLoading = false
	@State private var _enabling: String?
	@State private var _error: String?
	@State private var _modeTick = 0
	@StateObject private var _jitProgress = JITProgressModel()

	var body: some View {
		NBList(.localized("JIT")) {
			if let step = _jitProgress.step {
				Section {
					_jitProgressRow(step)
				}
			}
			NBSection(.localized("Sideloaded Apps")) {
				if _apps.isEmpty {
					if _isLoading {
						HStack { ProgressView(); Text(.localized("Loading…")) }
					} else {
						Text(.localized("No apps signed with your Apple ID found. Pair the device and turn on the loopback tunnel first."))
							.font(.footnote)
							.foregroundStyle(.secondary)
					}
				}
				ForEach(_apps) { app in
					HStack(spacing: 10) {
						VStack(alignment: .leading, spacing: 2) {
							Text(app.name ?? app.bundleID)
								.font(.body.weight(.semibold))
								.lineLimit(1)
							Text(app.bundleID)
								.font(.footnote)
								.foregroundStyle(.secondary)
								.lineLimit(1)
								.truncationMode(.middle)
						}
						Spacer(minLength: 4)
						HStack(spacing: 10) {
							Menu {
								ForEach(JITMode.allCases) { mode in
									Button {
										JITMode.setMode(mode, for: app.bundleID)
										_modeTick += 1
									} label: {
										if JITMode.mode(for: app.bundleID) == mode {
											Label(mode.title, systemImage: "checkmark")
										} else {
											Text(mode.title)
										}
									}
								}
							} label: {
								HStack(spacing: 3) {
									Text(JITMode.mode(for: app.bundleID).title)
										.lineLimit(1)
									Image(systemName: "chevron.down")
										.font(.caption2.weight(.semibold))
								}
								.font(.footnote.weight(.medium))
								.foregroundStyle(.secondary)
								.padding(.horizontal, 10)
								.padding(.vertical, 6)
								.background(Color(uiColor: .quaternarySystemFill), in: Capsule())
							}
							.buttonStyle(.borderless)
							Button {
								_enable(app)
							} label: {
								Text(.localized("Enable JIT"))
									.font(.subheadline.weight(.semibold))
									.lineLimit(1)
									.padding(.horizontal, 10)
									.padding(.vertical, 6)
									.background(Color(uiColor: .quaternarySystemFill), in: Capsule())
							}
							.buttonStyle(.borderless)
							.disabled(_enabling != nil)
						}
						.layoutPriority(1)
						.fixedSize(horizontal: true, vertical: false)
						if _enabling == app.bundleID { ProgressView() }
					}
					.contentShape(Rectangle())
					.contextMenu {
						Button {
							_enable(app)
						} label: {
							Label(.localized("Enable JIT"), systemImage: "bolt.horizontal.circle")
						}
						.disabled(_enabling != nil)
						Menu {
							ForEach(JITMode.allCases) { mode in
								Button {
									JITMode.setMode(mode, for: app.bundleID)
									_modeTick += 1
								} label: {
									if JITMode.mode(for: app.bundleID) == mode {
										Label(mode.title, systemImage: "checkmark")
									} else {
										Text(mode.title)
									}
								}
							}
						} label: {
							Label(.localized("JIT Mode"), systemImage: "slider.horizontal.3")
						}
					}
				}
			} footer: {
				Text(.localized("Launches the app suspended and attaches the debugger briefly, which enables JIT until the app quits. On newer devices the app may need to stay attached; if JIT does not stick, keep PPSign open and try again."))
			}
			if let _error {
				Section {
					Label(_error, systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.red)
				}
			}
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				if _isLoading {
					ProgressView()
				} else {
					Button {
						_load()
					} label: {
						Image(systemName: "arrow.clockwise")
							.accessibilityLabel(String.localized("Refresh"))
					}
				}
			}
		}
		.onAppear(perform: _load)
	}

	private func _load() {
		_isLoading = true
		_error = nil
		Task {
			do {
				let teams = AppleAccountStore.accounts.compactMap(\.teamID)
				let allApps = try await RustEngine.shared.sideloadedApps()
				// Real device list: drop cached icons of apps that are gone.
				SideloadedIconCache.prune(keeping: Set(allApps.map(\.bundleID)))
				let apps = allApps.filter { app in
					if let team = app.teamID, teams.contains(team) { return true }
					if teams.contains(where: { app.bundleID.hasSuffix("." + $0) }) { return true }
					return SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
				}
				_apps = apps
				_JITAppCache.save(apps)
			} catch {
				if _apps.isEmpty {
					_error = error.localizedDescription
				} else {
					FileLogger.log("JIT list refresh failed, kept cached list: \(error.localizedDescription)", category: "jit")
				}
			}
			_isLoading = false
		}
	}

	private func _enable(_ app: RustEngine.SideloadedApp) {
		_enabling = app.bundleID
		_error = nil
		let progress = _jitProgress
		Task {
			do {
				try await JITEnabler.enable(
					bundleID: app.bundleID,
					name: app.name ?? app.bundleID,
					onProgress: { step in progress.report(step) }
				)
				Toast.success(.localized("JIT enabled"), systemImage: "bolt.horizontal.circle.fill")
			} catch {
				_error = error.localizedDescription
			}
			progress.clear()
			_enabling = nil
		}
	}

	/// Compact status row shown while a JIT launch checks, downloads and
	/// mounts the Developer Disk Image and launches the app.
	@ViewBuilder
	private func _jitProgressRow(_ step: JITProgressStep) -> some View {
		VStack(alignment: .leading, spacing: 6) {
			HStack(spacing: 8) {
				if step.progress == nil {
					ProgressView()
						.controlSize(.small)
				}
				Text(step.message)
					.font(.footnote)
					.foregroundStyle(.secondary)
					.lineLimit(1)
					.minimumScaleFactor(0.75)
			}
			if let value = step.progress {
				ProgressView(value: value)
			}
		}
		.padding(.vertical, 2)
	}
}

// MARK: - Development certificates

struct DevCertificatesView: View {
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _certificates: [RustEngine.DevCertificate] = []
	@State private var _isLoading = false
	@State private var _error: String?
	@State private var _revoking: RustEngine.DevCertificate?
	@State private var _exporting: RustEngine.DevCertificate?
	@State private var _exportPassword = ""
	@State private var _exportURL: URL?
	@State private var _importData: Data?
	@State private var _importPassword = ""

	var body: some View {
		NBList(.localized("Development Certificates")) {
			Section {
				if _isLoading && _certificates.isEmpty {
					HStack { ProgressView(); Text(.localized("Loading…")) }
				} else if _certificates.isEmpty {
					Text(.localized("No development certificates. Add an Apple ID first."))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				ForEach(_certificates) { cert in
					VStack(alignment: .leading, spacing: 2) {
						HStack {
							Text(cert.name.isEmpty ? cert.serialNumber : cert.name)
								.font(.body.weight(.semibold))
							if cert.isSigning {
								Text(.localized("Signing"))
									.font(.caption.weight(.bold))
									.padding(.horizontal, 6)
									.padding(.vertical, 2)
									.background(Color.green.opacity(0.2), in: Capsule())
							}
						}
						if let machine = cert.machineName {
							Text(machine).font(.footnote).foregroundStyle(.secondary)
						}
						Text(cert.serialNumber)
							.font(.caption.monospaced())
							.foregroundStyle(.secondary)
						if let expiry = cert.expiration {
							Text(String.localized("Expires %@", arguments: expiry.formatted(date: .abbreviated, time: .omitted)))
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
					}
					.swipeActions(edge: .trailing) {
						Button(.localized("Revoke"), systemImage: "trash", role: .destructive) {
							_revoking = cert
						}
						if cert.isSigning {
							Button(.localized("Export"), systemImage: "square.and.arrow.up") {
								_exporting = cert
							}
							.tint(.accentColor)
						}
					}
				}
				Button(.localized("Use SideStore's Certificate"), systemImage: "arrow.triangle.2.circlepath") {
					_requestSideStoreCertificate()
				}
				Button(.localized("Import Certificate (.p12)"), systemImage: "square.and.arrow.down") {
					DocumentPicker.open([.data]) { urls in
							_importData = urls.first.flatMap { try? Data(contentsOf: $0) }
						}
				}
			} footer: {
				Text(.localized("Revoking a certificate breaks every app signed with it until they are re-signed."))
			}
			if let _error {
				Section {
					Label(_error, systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.red)
				}
			}
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				if _isLoading {
					ProgressView()
				} else {
					Button {
						_load()
					} label: {
						Image(systemName: "arrow.clockwise")
							.accessibilityLabel(String.localized("Refresh"))
					}
				}
			}
		}
		.onAppear(perform: _load)
		.confirmationDialog(
			.localized("Revoke Certificate"),
			isPresented: Binding(get: { _revoking != nil }, set: { if !$0 { _revoking = nil } }),
			titleVisibility: .visible
		) {
			Button(.localized("Revoke"), role: .destructive) {
				if let cert = _revoking { _revoke(cert) }
				_revoking = nil
			}
			Button(.localized("Cancel"), role: .cancel) { _revoking = nil }
		}
		.alert(.localized("Export Certificate"), isPresented: Binding(
			get: { _exporting != nil }, set: { if !$0 { _exporting = nil } }
		)) {
			SecureField(.localized("Password"), text: $_exportPassword)
			Button(.localized("Export")) {
				if let cert = _exporting { _export(cert) }
				_exporting = nil
			}
			Button(.localized("Cancel"), role: .cancel) { _exporting = nil }
		} message: {
			Text(.localized("Set a password for the .p12 file."))
		}
		.alert(.localized("Import Certificate"), isPresented: Binding(
			get: { _importData != nil }, set: { if !$0 { _importData = nil } }
		)) {
			SecureField(.localized("Password"), text: $_importPassword)
			Button(.localized("Import")) {
				if let data = _importData { _import(data) }
				_importData = nil
			}
			Button(.localized("Cancel"), role: .cancel) { _importData = nil }
		} message: {
			Text(.localized("Sign with the certificate in this .p12 (for example exported from SideInstaller) instead of creating a new one. Leave the password empty if it has none."))
		}
		.sheet(item: $_exportURL) { url in
			ShareSheet(items: [url])
		}
	}

	private func _load() {
		_isLoading = true
		_error = nil
		Task {
			do {
				_certificates = try await _engine.devCertificates()
			} catch {
				_error = error.localizedDescription
			}
			_isLoading = false
		}
	}

	private func _revoke(_ cert: RustEngine.DevCertificate) {
		Task {
			do {
				try await _engine.revokeCertificate(serialNumber: cert.serialNumber)
				Toast.success(.localized("Certificate revoked"))
				_load()
			} catch {
				_error = error.localizedDescription
			}
		}
	}

	/// Asks SideStore for its certificate; it confirms, then sends it back
	/// through the ppsign://certificate link handled in PPSignApp.
	private func _requestSideStoreCertificate() {
		let template = "ppsign://certificate?data=$(BASE64_CERT)&password=$(PASSWORD)"
			.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
		guard let url = URL(string: "sidestore://certificate?callback_template=\(template)") else { return }
		UIApplication.shared.open(url) { opened in
			if !opened {
				DispatchQueue.main.async {
					_error = .localized("SideStore isn't installed, so there's no certificate to get from it.")
				}
			}
		}
	}

	private func _import(_ data: Data) {
		let password = _importPassword
		_importPassword = ""
		Task {
			do {
				try await _engine.importCertificate(data: data, password: password)
				Toast.success(.localized("Certificate imported"))
				_load()
			} catch {
				_error = error.localizedDescription
			}
		}
	}

	private func _export(_ cert: RustEngine.DevCertificate) {
		let password = _exportPassword
		_exportPassword = ""
		Task {
			do {
				let url = FileManager.default.temporaryDirectory
					.appendingPathComponent("certificate.p12")
				try await _engine.exportCertificate(
					serialNumber: cert.serialNumber, password: password, to: url.path
				)
				_exportURL = url
			} catch {
				_error = error.localizedDescription
			}
		}
	}
}

extension URL: @retroactive Identifiable {
	public var id: String { absoluteString }
}

struct ShareSheet: UIViewControllerRepresentable {
	var items: [Any]
	func makeUIViewController(context: Context) -> UIActivityViewController {
		UIActivityViewController(activityItems: items, applicationActivities: nil)
	}
	func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - App ID permissions

struct AppIDsView: View {
	@ObservedObject private var _engine = RustEngine.shared
	@State private var _appIDs: [RustEngine.AppIDEntry] = []
	@State private var _isLoading = false
	@State private var _error: String?
	@State private var _selected: RustEngine.AppIDEntry?

	/// `feature` is the key Apple reports in the App ID's feature list when
	/// the capability is on; nil when Apple doesn't report it there.
	static let capabilities: [(id: String, name: String, feature: String?)] = [
		("INCREASED_MEMORY_LIMIT", "Increased Memory Limit", nil),
		("EXTENDED_VIRTUAL_ADDRESSING", "Extended Virtual Addressing", nil),
		("INCREASED_MEMORY_LIMIT_DEBUGGING", "Increased Debugging Memory Limit", nil),
		("APP_GROUPS", "App Groups", "APG3427HIY"),
		("GAME_CENTER", "Game Center", "gameCenter"),
		("IN_APP_PURCHASE", "In-App Purchase", "inAppPurchase"),
		("INTER_APP_AUDIO", "Inter-App Audio", "IAD53UNK2F"),
		("HEALTHKIT", "HealthKit", "HK421J6T7P"),
		("HOMEKIT", "HomeKit", "homeKit"),
		("PERSONAL_VPN", "Personal VPN", "V66P55NK2I"),
		("WIRELESS_ACCESSORY_CONFIGURATION", "Wireless Accessory Configuration", "WC421J6T7P"),
		("DATA_PROTECTION", "Data Protection", "dataProtection"),
	]

	var body: some View {
		NBList(.localized("App ID Permissions")) {
			Section {
				if _isLoading && _appIDs.isEmpty {
					HStack { ProgressView(); Text(.localized("Loading…")) }
				} else if _appIDs.isEmpty {
					Text(.localized("No App IDs. Add an Apple ID first."))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				ForEach(_appIDs) { entry in
					Button {
						_selected = entry
					} label: {
						HStack {
							VStack(alignment: .leading, spacing: 2) {
								Text(entry.name.isEmpty ? entry.identifier : entry.name)
									.font(.body.weight(.semibold))
									.foregroundStyle(.primary)
								Text(entry.identifier)
									.font(.footnote)
									.foregroundStyle(.secondary)
									.lineLimit(1)
									.truncationMode(.tail)
							}
							Spacer()
							Image(systemName: "chevron.right")
								.foregroundStyle(.secondary)
						}
					}
				}
			} footer: {
				Text(.localized("Enabling a capability changes the next provisioning profile; re-sign and reinstall the app for it to take effect."))
			}
			if let _error {
				Section {
					Label(_error, systemImage: "exclamationmark.triangle.fill")
						.font(.footnote)
						.foregroundStyle(.red)
				}
			}
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				if _isLoading {
					ProgressView()
				} else {
					Button {
						_load()
					} label: {
						Image(systemName: "arrow.clockwise")
							.accessibilityLabel(String.localized("Refresh"))
					}
				}
			}
		}
		.onAppear(perform: _load)
		.sheet(item: $_selected) { entry in
			CapabilityPickerView(entry: entry) {
				await _reload(after: entry.appIDID)
			}
		}
	}

	private func _load() {
		_isLoading = true
		_error = nil
		Task {
			do {
				_appIDs = try await _engine.appIDs()
			} catch {
				_error = error.localizedDescription
			}
			_isLoading = false
		}
	}

	/// Re-fetches the team's App IDs after a capability change and returns
	/// the updated entry for the picker, keeping the outer list in sync.
	private func _reload(after appIDID: String) async -> RustEngine.AppIDEntry? {
		do {
			let apps = try await _engine.appIDs()
			_appIDs = apps
			_error = nil
			return apps.first { $0.appIDID == appIDID }
		} catch {
			_error = error.localizedDescription
			return nil
		}
	}
}

struct CapabilityPickerView: View {
	private struct CapabilityOutcome: Identifiable {
		let capability: String
		let ok: Bool
		let error: String
		var id: String { capability }
	}

	@State private var _entry: RustEngine.AppIDEntry
	private let _reload: () async -> RustEngine.AppIDEntry?
	@Environment(\.dismiss) private var _dismiss
	@State private var _chosen: Set<String> = [
		"INCREASED_MEMORY_LIMIT",
		"EXTENDED_VIRTUAL_ADDRESSING",
		"INCREASED_MEMORY_LIMIT_DEBUGGING",
	]
	@State private var _isWorking = false
	@State private var _outcomes: [CapabilityOutcome] = []
	@State private var _error: String?

	init(entry: RustEngine.AppIDEntry, reload: @escaping () async -> RustEngine.AppIDEntry?) {
		__entry = State(initialValue: entry)
		_reload = reload
	}

	private var _failedOutcomes: [CapabilityOutcome] {
		_outcomes.filter { !$0.ok }
	}

	var body: some View {
		NavigationStack {
			List {
				if _isWorking {
					Section {
						HStack(spacing: 8) {
							ProgressView()
							Text(.localized("Loading…"))
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
					}
				}
				if let _error {
					Section {
						Label(_error, systemImage: "exclamationmark.triangle.fill")
							.font(.footnote)
							.foregroundStyle(.red)
					}
				} else if !_outcomes.isEmpty {
					Section {
						Label(
							String.localized(
								"%lld of %lld enabled. Re-sign and reinstall the app for it to take effect.",
								arguments: _outcomes.count - _failedOutcomes.count, _outcomes.count
							),
							systemImage: _failedOutcomes.isEmpty ? "checkmark.circle.fill" : "xmark.circle.fill"
						)
						.font(.footnote.weight(.medium))
						.foregroundStyle(_failedOutcomes.isEmpty ? Color.green : Color.red)
						ForEach(_failedOutcomes) { outcome in
							VStack(alignment: .leading, spacing: 2) {
								Text(_displayName(for: outcome.capability))
									.font(.footnote.weight(.semibold))
									.foregroundStyle(.red)
								if !outcome.error.isEmpty {
									Text(outcome.error)
										.font(.footnote)
										.foregroundStyle(.red)
								}
							}
						}
					}
				}
				Section {
					ForEach(AppIDsView.capabilities, id: \.id) { capability in
						Button {
							if _chosen.contains(capability.id) {
								_chosen.remove(capability.id)
							} else {
								_chosen.insert(capability.id)
							}
						} label: {
							HStack {
								Text(capability.name)
									.foregroundStyle(.primary)
								if let feature = capability.feature,
								   _entry.enabledFeatures.contains(feature) {
									Text(.localized("Enabled"))
										.font(.caption.weight(.bold))
										.padding(.horizontal, 6)
										.padding(.vertical, 2)
										.background(Color.green.opacity(0.2), in: Capsule())
										.foregroundStyle(.green)
								}
								Spacer()
								if _chosen.contains(capability.id) {
									Image(systemName: "checkmark")
										.foregroundStyle(Color.accentColor)
								}
							}
						}
					}
				} footer: {
					Text(_entry.identifier)
						.lineLimit(1)
						.truncationMode(.tail)
				}
				if !_entry.enabledFeatures.isEmpty {
					Section {
						ForEach(_entry.enabledFeatures.sorted(), id: \.self) { feature in
							HStack {
								Image(systemName: "checkmark.circle.fill")
									.foregroundStyle(.green)
								Text(feature)
									.font(.footnote.monospaced())
							}
						}
					} header: {
						Text(.localized("Enabled on this App ID"))
					} footer: {
						Text(.localized("As reported by Apple. Memory limits are not reported here; enabling them again is harmless."))
					}
				}
			}
			.navigationTitle(.localized("Permissions"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _dismiss() }
				}
				ToolbarItem(placement: .confirmationAction) {
					if _isWorking {
						ProgressView()
					} else {
						Button(.localized("Enable")) { _enable() }
							.appToolbarAction()
							.disabled(_chosen.isEmpty)
					}
				}
			}
		}
	}

	private func _displayName(for id: String) -> String {
		AppIDsView.capabilities.first { $0.id == id }?.name ?? id
	}

	private func _enable() {
		_isWorking = true
		_outcomes = []
		_error = nil
		Task {
			do {
				let results = try await RustEngine.shared.enableCapabilities(
					appIDID: _entry.appIDID, capabilities: Array(_chosen)
				)
				_outcomes = results.compactMap { result in
					guard let capability = result["capability"] as? String else { return nil }
					return CapabilityOutcome(
						capability: capability,
						ok: result["ok"] as? Bool == true,
						error: result["error"] as? String ?? ""
					)
				}
				if _outcomes.isEmpty {
					_error = String.localized("An unknown error occurred")
				}
				// Apple's answer after the change, not the snapshot from when
				// this sheet opened; also refreshes the outer list.
				if let updated = await _reload() {
					_entry = updated
				}
			} catch {
				_error = error.localizedDescription
			}
			_isWorking = false
		}
	}
}
