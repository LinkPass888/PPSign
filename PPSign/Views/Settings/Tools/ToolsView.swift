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
	@State private var _modeTick = 0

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
				try await JITEnabler.enable(bundleID: app.bundleID, name: app.name ?? app.bundleID)
				Toast.success(.localized("JIT enabled"), systemImage: "bolt.horizontal.circle.fill")
			} catch {
				_error = error.localizedDescription
			}
			_enabling = nil
		}
	}
}

enum JITEnabler {
	static func enable(bundleID: String, name: String) async throws {
		let mode = JITMode.mode(for: bundleID)
		let proto = JITApps.resolve(mode, appName: name)
		try await Task.detached(priority: .userInitiated) {
			try _enable(bundleID: bundleID, proto: proto)
		}.value
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _enable(bundleID: String, proto: JITProtocol) throws {
		var server: OpaquePointer?
		try HeartbeatManager.shared.connectRSD { remote_server_connect_rsd($0, $1, &server) }
		guard let server else { throw RustEngineError(message: "remote server was null") }
		defer { remote_server_free(server) }

		var control: OpaquePointer?
		try _check(process_control_new(server, &control))
		guard let control else { throw RustEngineError(message: "process control was null") }
		defer { process_control_free(control) }

		// LiveContainer relaunches itself (exit 45) to open a guest app;
		// follow it, as SideInstaller does, up to three times.
		for attempt in 0...3 {
			var pid: UInt64 = 0
			try _check(process_control_launch_app(
				control, bundleID, nil, 0, nil, 0, true, true, &pid
			))

			var proxy: OpaquePointer?
			try HeartbeatManager.shared.connectRSD { debug_proxy_connect_rsd($0, $1, &proxy) }
			guard let proxy else { throw RustEngineError(message: "debug proxy was null") }
			defer { debug_proxy_free(proxy) }

			_ = try _command(proxy, "QStartNoAckMode")
			var answer = try _command(proxy, String(format: "vAttach;%llx", pid))
			while answer.hasPrefix("O"), answer != "OK" {
				answer = try _command(proxy, "")
			}
			guard proto.staysAttached else {
				_ = try? _command(proxy, "D")
				return
			}
			let exitCode = try _serve(proxy, proto: proto)
			if exitCode != 45 || attempt == 3 { return }
			Thread.sleep(forTimeInterval: 1)
		}
	}

	/// Stay attached answering the app's breakpoint calls until it lets
	/// go or ends, as SideInstaller does.
	private nonisolated static func _serve(_ proxy: OpaquePointer, proto: JITProtocol) throws -> UInt8? {
		var regionsLeft = Int.max
		if case .legacy(let regions) = proto { regionsLeft = regions }
		var answer = try _resume(proxy, "c")
		while true {
			guard let stop = _StopReply(answer) else {
				answer = try _resume(proxy, "c")
				continue
			}
			switch stop.reason {
			case .exited(let code):
				return code
			case .killed:
				return nil
			case .signal(let signal):
				switch try _act(proxy, stop: stop, signal: signal, proto: proto, regionsLeft: &regionsLeft) {
				case .resume:
					answer = try _resume(proxy, "c")
				case .pass(let sig, let thread):
					answer = try _resume(proxy, "vCont;S\(String(format: "%02x", sig)):\(thread)")
				case .detach:
					_ = try? _command(proxy, "D")
					return nil
				}
			}
		}
	}

	private enum _Action {
		case resume
		case pass(UInt8, String)
		case detach
	}

	private nonisolated static func _act(
		_ proxy: OpaquePointer, stop: _StopReply, signal: UInt8,
		proto: JITProtocol, regionsLeft: inout Int
	) throws -> _Action {
		guard let thread = stop.thread,
		      let pc = try _register(proxy, stop: stop, thread: thread, number: 32),
		      let immediate = try _brkImmediate(proxy, pc: pc)
		else { return _pass(signal, thread: stop.thread ?? "") }
		switch proto {
		case .detach:
			return .detach
		case .universal:
			return try _universal(proxy, stop: stop, thread: thread, immediate: immediate, pc: pc, signal: signal)
		case .legacy:
			guard immediate == 0x69 else { return _pass(signal, thread: thread) }
			let address = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			if address != 0 { try _prepareRegion(proxy, address: address, size: size) }
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			regionsLeft -= 1
			return regionsLeft > 0 ? .resume : .detach
		case .geode:
			return try _geode(proxy, stop: stop, thread: thread, immediate: immediate, pc: pc, signal: signal)
		}
	}

	private nonisolated static func _pass(_ signal: UInt8, thread: String) -> _Action {
		if signal == 0 || signal == UInt8(SIGINT) || signal == UInt8(SIGSTOP) || thread.isEmpty {
			return .resume
		}
		return .pass(signal, thread)
	}

	private nonisolated static func _universal(
		_ proxy: OpaquePointer, stop: _StopReply, thread: String,
		immediate: UInt16, pc: UInt64, signal: UInt8
	) throws -> _Action {
		switch immediate {
		case 0xf00d:
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			let call = try _register(proxy, stop: stop, thread: thread, number: 16) ?? .max
			switch call {
			case 0:
				return .detach
			case 1:
				let requested = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
				let size = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
				guard requested != 0 || size != 0 else { return .resume }
				var address = requested
				if address == 0 {
					let answer = try _command(proxy, "_M\(String(size, radix: 16)),rx")
					guard let allocated = UInt64(answer, radix: 16), allocated != 0 else { return .resume }
					address = allocated
				}
				try _prepareRegion(proxy, address: address, size: size)
				try _setRegister(proxy, thread: thread, number: 0, value: address)
				return .resume
			default:
				return .resume
			}
		case 0x68:
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			return .resume
		case 0x69:
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			try _setRegister(proxy, thread: thread, number: 0, value: 0xE000_0069)
			return .resume
		default:
			return _pass(signal, thread: thread)
		}
	}

	private nonisolated static func _geode(
		_ proxy: OpaquePointer, stop: _StopReply, thread: String,
		immediate: UInt16, pc: UInt64, signal: UInt8
	) throws -> _Action {
		switch immediate {
		case 0x69:
			let address = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			try _prepareRegion(proxy, address: address, size: size > 0 ? size : 0x10000)
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			return .resume
		case 0x70:
			let destination = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let source = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 2) ?? 0
			if size <= 0x1000_0000 {
				var offset: UInt64 = 0
				while offset < size {
					let length = min(UInt64(0x4000), size - offset)
					let bytes = try _command(proxy, "m\(String(source &+ offset, radix: 16)),\(String(length, radix: 16))")
					guard bytes.utf8.count == Int(length) * 2 else { break }
					_ = try _command(proxy, "M\(String(destination &+ offset, radix: 16)),\(String(length, radix: 16)):\(bytes)")
					offset += length
				}
			}
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			return .resume
		case 0x71:
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			return .detach
		default:
			return _pass(signal, thread: thread)
		}
	}

	private nonisolated static func _prepareRegion(_ proxy: OpaquePointer, address: UInt64, size: UInt64) throws {
		guard size > 0, size <= 0x4000_0000 else { return }
		let pageSize: UInt64 = 16_384
		let pages = (size + pageSize - 1) / pageSize
		for page in 0..<pages {
			_ = try _command(proxy, "M\(String(address + page * pageSize, radix: 16)),1:00")
		}
	}

	private nonisolated static func _brkImmediate(_ proxy: OpaquePointer, pc: UInt64) throws -> UInt16? {
		let answer = try _command(proxy, "m\(String(pc, radix: 16)),4")
		guard answer.utf8.count == 8, let value = _littleEndian(answer) else { return nil }
		let instruction = UInt32(truncatingIfNeeded: value)
		guard instruction & 0xFFE0_001F == 0xD420_0000 else { return nil }
		return UInt16((instruction >> 5) & 0xFFFF)
	}

	private nonisolated static func _register(
		_ proxy: OpaquePointer, stop: _StopReply, thread: String, number: Int
	) throws -> UInt64? {
		if let value = stop.registers[number] { return value }
		let answer = try _command(proxy, "p\(String(number, radix: 16));thread:\(thread);")
		return _littleEndian(answer)
	}

	private nonisolated static func _setRegister(
		_ proxy: OpaquePointer, thread: String, number: Int, value: UInt64
	) throws {
		var hex = ""
		for i in 0..<8 {
			hex += String(format: "%02x", UInt8(truncatingIfNeeded: value >> (i * 8)))
		}
		_ = try _command(proxy, "P\(String(number, radix: 16))=\(hex);thread:\(thread);")
	}

	private nonisolated static func _littleEndian(_ hex: String) -> UInt64? {
		guard hex.utf8.count % 2 == 0, hex.allSatisfy(\.isHexDigit) else { return nil }
		var value: UInt64 = 0
		var index = hex.startIndex
		var shift: UInt64 = 0
		while index < hex.endIndex {
			let next = hex.index(index, offsetBy: 2)
			guard let byte = UInt64(hex[index..<next], radix: 16) else { return nil }
			value |= byte << shift
			shift += 8
			index = next
		}
		return value
	}

	private struct _StopReply {
		enum Reason {
			case signal(UInt8)
			case exited(UInt8)
			case killed
		}
		let reason: Reason
		let thread: String?
		let registers: [Int: UInt64]

		init?(_ answer: String) {
			guard let first = answer.first else { return nil }
			switch first {
			case "W": reason = .exited(UInt8(answer.dropFirst().prefix(2), radix: 16) ?? 0)
			case "X": reason = .killed
			case "S", "T":
				guard answer.count >= 3,
				      let signal = UInt8(answer.dropFirst().prefix(2), radix: 16)
				else { return nil }
				reason = .signal(signal)
			default:
				return nil
			}
			var thread: String?
			var registers: [Int: UInt64] = [:]
			for field in answer.dropFirst(3).split(separator: ";") {
				if field.hasPrefix("thread:") {
					thread = String(field.dropFirst(7))
				} else if let colon = field.firstIndex(of: ":"),
				          let number = Int(field[..<colon], radix: 16),
				          let value = JITEnabler._littleEndian(String(field[field.index(after: colon)...])) {
					registers[number] = value
				}
			}
			self.thread = thread
			self.registers = registers
		}
	}

	private nonisolated static func _resume(_ proxy: OpaquePointer, _ command: String) throws -> String {
		var answer = try _command(proxy, command)
		while answer.hasPrefix("O"), answer != "OK" {
			answer = try _command(proxy, "")
		}
		return answer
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
	@State private var _importData: Data?
	@State private var _importPassword = ""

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
				Button(.localized("Use SideStore's Certificate"), systemImage: "arrow.triangle.2.circlepath") {
					_requestSideStoreCertificate()
				}
				Button(.localized("Import Certificate (.p12)"), systemImage: "square.and.arrow.down") {
					DocumentPicker.open([.data]) { urls in
							_importData = urls.first.flatMap { try? Data(contentsOf: $0) }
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
						.appToolbarAction()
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
