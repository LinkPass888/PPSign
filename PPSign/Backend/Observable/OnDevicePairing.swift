//
//  OnDevicePairing.swift
//  PPSign
//
//  On-device RPPairing host, driven by the Rust engine's si_pairing_* FFI
//  (SideInstaller by FrizzleM). Bonjour advertising stays in Swift: the
//  ready callback hands over the service id, port, and TXT records.
//

import UIKit
import UserNotifications
import dnssd
import SideInstallerFFI

@available(iOS 27.0, *)
@MainActor
final class OnDevicePairing: ObservableObject {
	static let shared = OnDevicePairing()

	enum State: Equatable {
		case idle
		case waiting
		case pin(String)
		case paired
		case failed(String)

		var isActive: Bool {
			switch self {
			case .waiting, .pin: true
			default: false
			}
		}
	}

	@Published private(set) var state: State = .idle

	private var _session = UUID()
	private var _service: DNSServiceRef?
	private var _cancelHandle: OpaquePointer?
	private var _keepAlive: BackgroundTaskManager?
	private var _timeout: Task<Void, Never>?

	nonisolated private static let _serviceType = "_remotepairing-pairable-host._tcp"
	// The device keys its pairing record by the host identity derived from
	// this name. Installs already paired keep the legacy name so their pairing
	// is not orphaned; fresh pairings use the new PPSign identity.
	nonisolated private static var _hostName: String {
		HeartbeatManager.hasAnyPairingFile() ? "RyukSign" : "PPSign"
	}
	nonisolated private static let _hostModel = "Mac17,7"
	nonisolated private static let _notificationID = "PPSign.pairing"
	nonisolated private static let _altIRKKey = "PPSign.rpPairingHostAltIRK"

	// MARK: Control

	func start() {
		guard !state.isActive else { return }

		let session = UUID()
		_session = session
		state = .waiting
		PairingLiveActivity.shared.start()

		UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
		_keepAlive = BackgroundTaskManager(
			taskName: "Pairing",
			expirationTitle: .localized("Pairing paused"),
			expirationBody: .localized("Open PPSign to finish pairing.")
		)
		_keepAlive?.start()
		_timeout = Task { [weak self] in
			try? await Task.sleep(for: .seconds(600))
			guard !Task.isCancelled else { return }
			self?.cancel()
			self?._finish(.failure(PairingError(.localized("Pairing timed out"))), session: session)
		}

		let cancelHandle = si_pairing_cancel_new()
		_cancelHandle = cancelHandle

		// si_pairing_run_host blocks until paired, failed, or cancelled.
		DispatchQueue.global(qos: .userInitiated).async {
			let result = Self._pair(session: session, cancelHandle: cancelHandle)
			si_pairing_cancel_free(cancelHandle)
			Task { @MainActor in self._finish(result, session: session) }
		}
	}

	func cancel() {
		guard state.isActive else { return }
		_session = UUID()
		PairingLiveActivity.shared.finish(paired: false)
		if let _cancelHandle { si_pairing_cancel(_cancelHandle) }
		_teardown()
		state = .idle
	}

	func reset() {
		try? FileManager.default.removeItem(atPath: HeartbeatManager.rsdPairingFile())
		// The legacy single file may hold an old on-device RP record; remove it
		// too, unless it is the user's Classic pairing.
		let legacy = HeartbeatManager.pairingFile()
		if FileManager.default.fileExists(atPath: legacy),
		   !HeartbeatManager.isClassicPairingFile(at: legacy) {
			try? FileManager.default.removeItem(atPath: legacy)
		}
		UserDefaults.standard.removeObject(forKey: Self._altIRKKey)
		state = .idle
	}

	// MARK: Flow

	private func _finish(_ result: Result<Void, PairingError>?, session: UUID) {
		guard _session == session, let result else { return }
		_session = UUID()
		_teardown()

		switch result {
		case .success:
			state = .paired
			PairingLiveActivity.shared.finish(paired: true)
			_notify(.localized("Paired. The pairing file is saved."))
			HeartbeatManager.shared.start(true)
		case .failure(let error):
			state = .failed(error.message)
			PairingLiveActivity.shared.finish(paired: false)
			_notify(error.message)
		}
	}

	fileprivate func _showPin(_ pin: String) {
		guard state.isActive else { return }
		guard !pin.isEmpty else {
			// The code typed on the iPhone was wrong; the host waits for another try.
			state = .waiting
			PairingLiveActivity.shared.waiting()
			return
		}
		state = .pin(pin)
		PairingLiveActivity.shared.show(code: pin)
		_post(title: .localized("Pairing PIN"), body: pin, timeSensitive: true)
	}

	fileprivate func _advertise(serviceID: String, port: UInt16, txt: [String: Data]) {
		guard state.isActive else { return }
		if let _service {
			DNSServiceRefDeallocate(_service)
			self._service = nil
		}
		var record = Data()
		for (key, value) in txt.sorted(by: { $0.key < $1.key }) {
			let entry = Data(key.utf8) + Data("=".utf8) + value
			guard entry.count <= 255 else { continue }
			record.append(UInt8(entry.count))
			record.append(entry)
		}
		var ref: DNSServiceRef?
		let error = record.withUnsafeBytes { bytes in
			DNSServiceRegister(
				&ref, 0, 0, serviceID, Self._serviceType, nil, nil,
				port.bigEndian, UInt16(record.count), bytes.baseAddress, nil, nil
			)
		}
		if error == kDNSServiceErr_NoError { _service = ref }
	}

	private func _notify(_ body: String) {
		guard UIApplication.shared.applicationState != .active else { return }
		_post(title: .localized("On-Device Pairing"), body: body, timeSensitive: false)
	}

	private func _post(title: String, body: String, timeSensitive: Bool) {
		let content = UNMutableNotificationContent()
		content.title = title
		content.body = body
		content.sound = .default
		if timeSensitive { content.interruptionLevel = .timeSensitive }
		guard content.applyCategory(.pairing) else { return }
		UNUserNotificationCenter.current().add(
			UNNotificationRequest(identifier: Self._notificationID, content: content, trigger: nil)
		)
	}

	private func _teardown() {
		if let _service {
			DNSServiceRefDeallocate(_service)
			self._service = nil
		}
		_cancelHandle = nil
		_keepAlive?.stop()
		_keepAlive = nil
		_timeout?.cancel()
		_timeout = nil
		UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self._notificationID])
	}
}

// MARK: - Pairing run
@available(iOS 27.0, *)
extension OnDevicePairing {
	struct PairingError: Error {
		let message: String
		init(_ message: String) { self.message = message }
	}

	// nil means the session was cancelled.
	nonisolated private static func _pair(
		session: UUID,
		cancelHandle: OpaquePointer?
	) -> Result<Void, PairingError>? {
		let outPath = HeartbeatManager.rsdPairingFile()
		let altIRK = UserDefaults.standard.string(forKey: _altIRKKey) ?? ""
		let ctx = UnsafeMutableRawPointer(Unmanaged.passUnretained(shared).toOpaque())

		var result = SIPairResult()
		let rc = "0.0.0.0".withCString { bind in
			_hostName.withCString { name in
				_hostModel.withCString { model in
					outPath.withCString { out in
						altIRK.withCString { irk in
							"".withCString { identifier in
								si_pairing_run_host(
									bind, 0, name, model, out, irk, identifier,
									_pairReadyCallback, _pairPinCallback, ctx,
									cancelHandle, &result
								)
							}
						}
					}
				}
			}
		}
		defer { si_pairing_result_free(&result) }

		if rc == 3 { return nil } // cancelled
		guard rc == 0 else {
			let detail = result.error.map { String(cString: $0) } ?? ""
			FileLogger.error("pairing failed (rc=\(rc)): \(detail)", category: "pairing")
			return .failure(PairingError(
				detail.isEmpty ? .localized("Couldn't start pairing") : detail
			))
		}

		// Any iPhone on the network can see the service; only keep a pairing
		// that came from this device (loopback or one of its own addresses).
		// The FFI has no accept filter, so this is checked after the fact and
		// a foreign pairing file is discarded.
		let address = result.device_address.map { String(cString: $0) } ?? ""
		guard _isOwnAddress(address) else {
			FileLogger.error("pairing from foreign address \(address) discarded", category: "pairing")
			try? FileManager.default.removeItem(atPath: outPath)
			return .failure(PairingError(.localized("Pairing came from another device and was discarded.")))
		}

		if let issued = result.host_alt_irk_hex.map({ String(cString: $0) }), !issued.isEmpty {
			UserDefaults.standard.set(issued, forKey: _altIRKKey)
		}
		let size = (try? FileManager.default.attributesOfItem(atPath: outPath)[.size] as? Int) ?? 0
		guard size > 0 else {
			return .failure(PairingError(.localized("Couldn't save the pairing file")))
		}
		HeartbeatManager.excludePairingFileFromBackup(at: outPath)
		return .success(())
	}

	nonisolated private static func _isOwnAddress(_ address: String) -> Bool {
		if address.isEmpty || address == "127.0.0.1" || address == "::1" { return true }
		var interfaces: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&interfaces) == 0, let first = interfaces else { return false }
		defer { freeifaddrs(interfaces) }
		var own: Set<String> = []
		var cursor: UnsafeMutablePointer<ifaddrs>? = first
		while let current = cursor {
			defer { cursor = current.pointee.ifa_next }
			guard let addr = current.pointee.ifa_addr,
				  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
			var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
			if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
				own.insert(String(cString: host))
			}
		}
		return own.contains(address)
	}
}

// MARK: - C callbacks

@available(iOS 27.0, *)
private let _pairReadyCallback: SIPairReadyCb = { ctx, serviceID, port, keys, vals, count in
	guard let ctx, let serviceID else { return }
	let pairing = Unmanaged<OnDevicePairing>.fromOpaque(ctx).takeUnretainedValue()
	let id = String(cString: serviceID)
	var txt: [String: Data] = [:]
	if let keys, let vals {
		for i in 0..<Int(count) {
			guard let key = keys[i], let value = vals[i] else { continue }
			txt[String(cString: key)] = Data(String(cString: value).utf8)
		}
	}
	DispatchQueue.main.async {
		MainActor.assumeIsolated {
			pairing._advertise(serviceID: id, port: port, txt: txt)
		}
	}
}

@available(iOS 27.0, *)
private let _pairPinCallback: SIPairPinCb = { pin, ctx in
	guard let pin, let ctx else { return }
	let pairing = Unmanaged<OnDevicePairing>.fromOpaque(ctx).takeUnretainedValue()
	let value = String(cString: pin)
	DispatchQueue.main.async {
		MainActor.assumeIsolated {
			pairing._showPin(value)
		}
	}
}
