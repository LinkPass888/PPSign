//
//  ToolsView.swift
//  PPSign
//
//  JIT, development certificates, and App ID capabilities,
//  backed by the Rust engine.
//

import SwiftUI
import NimbleViews
import SideInstallerFFI

// MARK: - JIT

struct JITView: View {
	@State private var _apps: [RustEngine.SideloadedApp] = []
	@State private var _isLoading = false
	@State private var _enabling: String?
	@State private var _error: String?

	var body: some View {
		NBList(.localized("JIT")) {
			NBSection(.localized("Sideloaded Apps")) {
				if _isLoading {
					HStack { ProgressView(); Text(.localized("Loading…")) }
				} else if _apps.isEmpty {
					Text(.localized("No apps signed with your Apple ID found. Pair the device and turn on the loopback tunnel first."))
						.font(.footnote)
						.foregroundStyle(.secondary)
				}
				ForEach(_apps) { app in
					HStack {
						VStack(alignment: .leading, spacing: 2) {
							Text(app.name ?? app.bundleID)
								.font(.body.weight(.semibold))
							Text(app.bundleID)
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
						Spacer()
						Button(.localized("Enable JIT")) {
							_enable(app)
						}
						.font(.subheadline.weight(.semibold))
						.disabled(_enabling != nil)
						if _enabling == app.bundleID { ProgressView() }
					}
				}
				Button(.localized("Refresh"), systemImage: "arrow.clockwise") {
					_load()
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
		.onAppear(perform: _load)
	}

	private func _load() {
		_isLoading = true
		_error = nil
		Task {
			do {
				let teams = AppleAccountStore.accounts.compactMap(\.teamID)
				_apps = try await RustEngine.shared.sideloadedApps().filter { app in
					if let team = app.teamID, teams.contains(team) { return true }
					if teams.contains(where: { app.bundleID.hasSuffix("." + $0) }) { return true }
					return SigningIdentityStore.choice(for: app.bundleID)?.isAppleID == true
				}
			} catch {
				_error = error.localizedDescription
			}
			_isLoading = false
		}
	}

	private func _enable(_ app: RustEngine.SideloadedApp) {
		_enabling = app.bundleID
		_error = nil
		Task {
			do {
				try await JITEnabler.enable(bundleID: app.bundleID)
				Toast.success(.localized("JIT enabled"), systemImage: "bolt.horizontal.circle.fill")
			} catch {
				_error = error.localizedDescription
			}
			_enabling = nil
		}
	}
}

enum JITEnabler {
	static func enable(bundleID: String) async throws {
		try await Task.detached(priority: .userInitiated) {
			try _enable(bundleID: bundleID)
		}.value
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _enable(bundleID: String) throws {
		// Launch suspended via DVT process control.
		var server: OpaquePointer?
		try HeartbeatManager.shared.connectRSD { remote_server_connect_rsd($0, $1, &server) }
		guard let server else { throw RustEngineError(message: "remote server was null") }
		defer { remote_server_free(server) }

		var control: OpaquePointer?
		try _check(process_control_new(server, &control))
		guard let control else { throw RustEngineError(message: "process control was null") }
		defer { process_control_free(control) }

		var pid: UInt64 = 0
		try _check(process_control_launch_app(
			control, bundleID, nil, 0, nil, 0, true, true, &pid
		))

		// Attach debugserver, then detach: being debugged enables W+X.
		var proxy: OpaquePointer?
		try HeartbeatManager.shared.connectRSD { debug_proxy_connect_rsd($0, $1, &proxy) }
		guard let proxy else { throw RustEngineError(message: "debug proxy was null") }
		defer { debug_proxy_free(proxy) }

		_ = try _command(proxy, "QStartNoAckMode")
		_ = try _command(proxy, String(format: "vAttach;%llx", pid))
		_ = try? _command(proxy, "D")
	}

	private nonisolated static func _command(_ proxy: OpaquePointer, _ name: String) throws -> String {
		guard let command = debugserver_command_new(name, nil, 0) else {
			throw RustEngineError(message: "debugserver command was null")
		}
		defer { debugserver_command_free(command) }
		var response: UnsafeMutablePointer<CChar>?
		try _check(debug_proxy_send_command(proxy, command, &response))
		guard let response else { return "" }
		defer { idevice_string_free(response) }
		return String(cString: response)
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

	var body: some View {
		NBList(.localized("Development Certificates")) {
			NBSection(.localized("Certificates")) {
				if _isLoading {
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
				Button(.localized("Refresh"), systemImage: "arrow.clockwise") { _load() }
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
		.onAppear(perform: _load)
		.sheet(item: $_engine.twoFactorRequest) { request in
			// Reuse login sheet prompts via Apple ID page if needed.
			Text(.localized("Two-Factor Authentication"))
				.presentationDetents([.medium])
		}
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
		("INCREASED_DEBUGGING_MEMORY_LIMIT", "Increased Debugging Memory Limit", nil),
		("APP_GROUPS", "App Groups", "APG3427HIY"),
		("GAME_CENTER", "Game Center", "gameCenter"),
		("IN_APP_PURCHASE", "In-App Purchase", "inAppPurchase"),
		("INTER_APP_AUDIO", "Inter-App Audio", "interAppAudio"),
		("HEALTHKIT", "HealthKit", "healthKit"),
		("HOMEKIT", "HomeKit", "homeKit"),
		("PERSONAL_VPN", "Personal VPN", "vpn"),
		("WIRELESS_ACCESSORY_CONFIGURATION", "Wireless Accessory Configuration", "wirelessAccessory"),
		("DATA_PROTECTION", "Data Protection", "dataProtection"),
	]

	var body: some View {
		NBList(.localized("App ID Permissions")) {
			NBSection(.localized("App IDs")) {
				if _isLoading {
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
							}
							Spacer()
							Image(systemName: "chevron.right")
								.foregroundStyle(.secondary)
						}
					}
				}
				Button(.localized("Refresh"), systemImage: "arrow.clockwise") { _load() }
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
		.onAppear(perform: _load)
		.sheet(item: $_selected) { entry in
			CapabilityPickerView(entry: entry)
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
}

struct CapabilityPickerView: View {
	var entry: RustEngine.AppIDEntry
	@Environment(\.dismiss) private var _dismiss
	@State private var _chosen: Set<String> = [
		"INCREASED_MEMORY_LIMIT",
		"EXTENDED_VIRTUAL_ADDRESSING",
		"INCREASED_DEBUGGING_MEMORY_LIMIT",
	]
	@State private var _isWorking = false
	@State private var _result: String?

	var body: some View {
		NavigationStack {
			List {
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
								   entry.enabledFeatures.contains(feature) {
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
					Text(entry.identifier)
				}
				if !entry.enabledFeatures.isEmpty {
					Section {
						ForEach(entry.enabledFeatures.sorted(), id: \.self) { feature in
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
				if let _result {
					Section { Text(_result).font(.footnote) }
				}
			}
			.navigationTitle(.localized("Permissions"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _dismiss() }
				}
				ToolbarItem(placement: .confirmationAction) {
					Button(.localized("Enable")) { _enable() }
						.disabled(_chosen.isEmpty || _isWorking)
				}
			}
		}
	}

	private func _enable() {
		_isWorking = true
		Task {
			do {
				let results = try await RustEngine.shared.enableCapabilities(
					appIDID: entry.appIDID, capabilities: Array(_chosen)
				)
				let ok = results.filter { $0["ok"] as? Bool == true }.count
				_result = String.localized(
					"%lld of %lld enabled. Re-sign and reinstall the app for it to take effect.",
					arguments: ok, results.count
				)
			} catch {
				_result = error.localizedDescription
			}
			_isWorking = false
		}
	}
}
