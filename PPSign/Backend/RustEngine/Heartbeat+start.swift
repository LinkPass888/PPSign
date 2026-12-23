//
//  Heartbeat+start.swift
//  Feather
//

import Foundation
import UIKit
import OSLog
import SideInstallerFFI

// MARK: - Class extension: start
extension HeartbeatManager {
	// MARK: - RSD State

	private static var _adapter: AdapterHandle?
	private static var _handshake: RsdHandshakeHandle?

	var adapter: AdapterHandle? {
		get { Self._adapter }
		set { Self._adapter = newValue }
	}

	var handshake: RsdHandshakeHandle? {
		get { Self._handshake }
		set { Self._handshake = newValue }
	}

	// MARK: - Start

	public func start(_ forceRestart: Bool = false) {
		guard !isRsd else {
			return
		}
		
		restartLock.lock()
		defer { restartLock.unlock() }

		restartWorkItem?.cancel()
		restartWorkItem = nil

		if isRestartInProgress && !forceRestart {
			Logger.heartbeat.debug("Restart already in progress, ignoring call")
			return
		}

		let existingThreadIsActive = heartbeatThread?.isExecuting ?? false

		if forceRestart {
			sessionId = arc4random()
			Logger.heartbeat.info("Forcing heartbeat restart with new session ID")

			adapter = nil
			handshake = nil
		} else if existingThreadIsActive {
			Logger.heartbeat.info("Heartbeat thread already running")
			return
		}

		if heartbeatThread != nil && !existingThreadIsActive {
			heartbeatThread = nil
		}

		isRestartInProgress = true

		heartbeatThread = Thread { [weak self] in
			guard let self = self else { return }

			self._establishHeartbeat { [weak self] error in
				guard let self = self else { return }

				self.restartLock.lock()
				defer { self.restartLock.unlock() }

				if let error = error {
					Logger.heartbeat.error("Heartbeat error: \(error.message.pointee)")
					self._scheduleRestart()
				} else {
					self.restartBackoffTime = 1.0
					self.isRestartInProgress = false
				}
			}
		}

		if let thread = heartbeatThread {
			thread.name = "idevice-heartbeat"
			thread.qualityOfService = .background
			thread.start()
			Logger.heartbeat.info("Started new heartbeat thread")
		}
	}

	// MARK: - Restart

	private func _scheduleRestart() {
		let workItem = DispatchWorkItem { [weak self] in
			guard let self = self else { return }

			self.restartLock.lock()
			self.isRestartInProgress = false
			self.restartWorkItem = nil
			self.restartLock.unlock()

			self.start()
		}

		restartWorkItem = workItem
		restartBackoffTime = min(restartBackoffTime * 1.5, 30.0)

		Logger.heartbeat.info("Scheduling restart in \(self.restartBackoffTime) seconds")

		DispatchQueue.main.asyncAfter(
			deadline: .now() + restartBackoffTime,
			execute: workItem
		)
	}

	// MARK: - Establish

	func _establishHeartbeat(
		completion: @escaping (IdeviceFfiError?) -> Void
	) {
		guard let pairingFile = getPairing() else {
			completion(nil)
			return
		}

		sessionId = arc4random()

		if !isRsd {
			guard checkSocketConnection().isConnected else {
				Logger.heartbeat.error("Socket connection failed")
				completion(nil)
				return
			}
		}

		_startHeartbeat(
			pairingFile: pairingFile,
			provider: &provider,
			sessionId: sessionId,
			completion: completion
		)
	}

	// MARK: - RSD Tunnel

	private static let _rsdLock = NSLock()
	private static var _rsdPort: UInt16?

	func connectRSD(_ connect: (AdapterHandle, RsdHandshakeHandle) -> UnsafeMutablePointer<IdeviceFfiError>?) throws {
		Self._rsdLock.lock()
		defer { Self._rsdLock.unlock() }

		if let adapter, let handshake {
			guard let error = connect(adapter, handshake) else { return }
			Logger.heartbeat.info("RSD connect failed (\(error.pointee.code)), rebuilding tunnel")
			idevice_error_free(error)
		}

		try _rebuildRSDTunnel()

		guard let adapter, let handshake else {
			throw IDeviceSwiftError(message: "Cannot find RSD adapter")
		}
		if let error = connect(adapter, handshake) {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private func _rebuildRSDTunnel() throws {
		if let handshake {
			rsd_handshake_free(handshake)
			self.handshake = nil
		}
		if let adapter {
			adapter_free(adapter)
			self.adapter = nil
		}

		guard let pairingFile = getPairingRsd() else {
			throw IDeviceSwiftError(message: .localized("No pairing file yet. Pair this device or import a pairing file in Advanced first."))
		}
		defer { rp_pairing_file_free(pairingFile) }

		var address = sockaddr_in()
		address.sin_family = sa_family_t(AF_INET)
		guard inet_pton(AF_INET, ipAddress, &address.sin_addr) == 1 else {
			throw IDeviceSwiftError(message: "Invalid IP address")
		}

		var lastError: IDeviceSwiftError?
		// The VPN can take a moment to route after it connects, so a first failure is often transient.
		let attempts = 3
		for attempt in 1...attempts {
			var tried: Set<UInt16> = []

			func open(_ port: UInt16) -> Bool {
				guard tried.insert(port).inserted else { return false }
				address.sin_port = CFSwapInt16HostToBig(port)
				guard let error = _createRSDTunnel(address, pairingFile: pairingFile) else {
					Self._rsdPort = port
					return true
				}
				Logger.heartbeat.error("RSD tunnel on port \(port) failed: \(error.pointee.code)")
				lastError = IDeviceSwiftError(error)
				idevice_error_free(error)
				return false
			}

			if open(Self._rsdPort ?? port_rsd) { return }
			for port in RSDPortDiscovery.ports() + [port_rsd] {
				if open(port) { return }
			}

			if attempt < attempts {
				Thread.sleep(forTimeInterval: Double(attempt))
			}
		}

		throw lastError ?? IDeviceSwiftError(message: "Cannot create RSD tunnel")
	}

	private func _createRSDTunnel(_ address: sockaddr_in, pairingFile: RpPairingFileHandle) -> UnsafeMutablePointer<IdeviceFfiError>? {
		var address = address
		var newAdapter: AdapterHandle?
		var newHandshake: RsdHandshakeHandle?

		let error = withUnsafePointer(to: &address) {
			$0.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { ptr in
				tunnel_create_rppairing(
					ptr,
					socklen_t(MemoryLayout<sockaddr_in>.size),
					"IdeviceKit",
					pairingFile,
					nil,
					nil,
					&newAdapter,
					&newHandshake
				)
			}
		}

		if error == nil {
			adapter = newAdapter
			handshake = newHandshake
		}
		return error
	}

	// MARK: - Direct Lockdown

	/// Returns a Classic provider that dials this device's lockdownd directly
	/// over the local Wi-Fi/hotspot interface, without a relay or loopback VPN.
	/// Reuses the cached provider while the interface address is unchanged and
	/// rebuilds it when the address changes (e.g. switching networks).
	func ensureDirectProvider() -> TcpProviderHandle? {
		directProviderLock.lock()
		defer { directProviderLock.unlock() }

		guard let interface = DirectLockdownTransport.bestInterface() else {
			if let directProvider {
				idevice_provider_free(directProvider)
				self.directProvider = nil
				directProviderAddress = nil
			}
			return nil
		}

		if let directProvider, directProviderAddress == interface.address {
			return directProvider
		}

		if let directProvider {
			Logger.heartbeat.info("Direct lockdown interface changed to \(interface.address), rebuilding provider")
			idevice_provider_free(directProvider)
			self.directProvider = nil
			directProviderAddress = nil
		}

		guard let pairingFile = getPairing() else { return nil }

		var newProvider: TcpProviderHandle?
		let error = si_direct_lockdown_provider_new(interface.address, pairingFile, "PPSign-Direct", &newProvider)
		if let error {
			// The pairing file is only consumed on success.
			idevice_pairing_file_free(pairingFile)
			Logger.heartbeat.error("Failed to create direct lockdown provider (\(error.pointee.code))")
			idevice_error_free(error)
			return nil
		}
		guard let newProvider else {
			idevice_pairing_file_free(pairingFile)
			return nil
		}
		directProvider = newProvider
		directProviderAddress = interface.address
		Logger.heartbeat.info("Direct lockdown provider ready via \(interface.name) (\(interface.address))")
		return newProvider
	}

	// MARK: - Start Heartbeat

	private func _startHeartbeat(
		pairingFile: IdevicePairingFile,
		provider: inout TcpProviderHandle?,
		sessionId: UInt32?,
		completion: @escaping (IdeviceFfiError?) -> Void
	) {
		let currentSession = sessionId

		var addr = sockaddr_in()
		memset(&addr, 0, MemoryLayout.size(ofValue: addr))
		addr.sin_family = sa_family_t(AF_INET)
		addr.sin_port = CFSwapInt16HostToBig(port)
		
		guard inet_pton(AF_INET, ipAddress, &addr.sin_addr) == 1 else {
			Logger.heartbeat.error("Invalid IP address")
			completion(nil)
			return
		}
		
		let result = withUnsafePointer(to: &addr) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
				idevice_tcp_provider_new(sockaddrPtr, pairingFile, "SS-Provider", &provider)
			}
		}
		
		if result != nil {
			Logger.heartbeat.error("Failed to create TCP provider")
			completion(result?.pointee)
			return
		}
		
		var heartbeatClient: HeartbeatClientHandle?
		let hbConnectResult = heartbeat_connect(provider, &heartbeatClient)
		
		if hbConnectResult != nil {
			Logger.heartbeat.error("Failed to start heartbeat client")
			completion(nil)
			return
		}
		
		completion(nil)
		
		_runHeartbeatLoop(
			heartbeatClient: heartbeatClient!,
			currentSession: currentSession,
			sessionId: sessionId
		)
	}

	// MARK: - Loop

	private func _runHeartbeatLoop(
		heartbeatClient: HeartbeatClientHandle,
		currentSession: UInt32?,
		sessionId: UInt32?
	) {
		var currentInterval: UInt64 = 15

		while true {
			if sessionId != currentSession {
				break
			}

			var nextInterval: UInt64 = 0

			let marcoResult = heartbeat_get_marco(
				heartbeatClient,
				currentInterval,
				&nextInterval
			)

			if marcoResult != nil {
				Logger.heartbeat.error("heartbeat_get_marco failed")
				heartbeat_client_free(heartbeatClient)
				return
			}

			DispatchQueue.main.async {
				NotificationCenter.default.post(name: .heartbeat, object: nil)
			}

			currentInterval = nextInterval + 5

			let poloResult = heartbeat_send_polo(heartbeatClient)

			if poloResult != nil {
				Logger.heartbeat.error("heartbeat_send_polo failed")
				heartbeat_client_free(heartbeatClient)
				return
			}
		}

		heartbeat_client_free(heartbeatClient)
	}
}
