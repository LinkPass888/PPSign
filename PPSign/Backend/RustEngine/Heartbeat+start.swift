//
//  Heartbeat+start.swift
//  Feather
//

import Foundation
import UIKit
import OSLog
import Darwin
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
	private static let _rsdHeartbeatLock = NSLock()
	private static var _rsdHeartbeat: RSDHeartbeat?

	/// A dedicated RSD tunnel for one JIT debugger session, so other UI calls
	/// (app lists, installs) rebuilding the shared tunnel can't end it.
	struct DedicatedRSDTunnel {
		let adapter: AdapterHandle
		let handshake: RsdHandshakeHandle
		let route: String
		/// True for the VPN-free direct lockdown route; its heartbeat is already
		/// answering over the tunnel.
		let direct: Bool
	}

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
		_stopSharedRSDHeartbeat()
		if let handshake {
			rsd_handshake_free(handshake)
			self.handshake = nil
		}
		if let adapter {
			adapter_free(adapter)
			self.adapter = nil
		}

		// Without the loopback VPN, 10.7.0.1 is unreachable. Use the same
		// VPN-free route SideInstaller 2.7.0 uses: a lo0-bound dual-stack
		// socket to this iPhone's own lockdownd:62078, then CoreDeviceProxy
		// for the RSD tunnel. (An RPPairing dial to 49152 on the LAN address
		// is reset by the device itself.)
		if !LoopbackVPN.isTunnelUp {
			do {
				let opened = try _openDirectLockdownTunnel()
				adapter = opened.adapter
				handshake = opened.handshake
				if let heartbeat = _startRSDHeartbeat(
					adapter: opened.adapter,
					handshake: opened.handshake,
					label: "Direct tunnel heartbeat"
				) {
					Self._rsdHeartbeatLock.lock()
					Self._rsdHeartbeat = heartbeat
					Self._rsdHeartbeatLock.unlock()
				}
				return
			} catch {
				let detail = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
				_logDirectFailure("Direct RSD tunnel unavailable: \(detail)")
				throw IDeviceSwiftError(message: String.localized(
					"Direct connection to this device failed (%@). Turn on the loopback VPN and try again.",
					arguments: detail
				))
			}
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

	/// Opens a dedicated RSD tunnel for a JIT session, independent of the
	/// shared adapter/handshake other UI calls rebuild.
	func openDedicatedRSDTunnel() throws -> DedicatedRSDTunnel {
		if !LoopbackVPN.isTunnelUp {
			let opened = try _openDirectLockdownTunnel()
			return DedicatedRSDTunnel(
				adapter: opened.adapter,
				handshake: opened.handshake,
				route: "direct: \(opened.route)",
				direct: true
			)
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

		var ports: [UInt16] = []
		if let cached = Self._rsdPort { ports.append(cached) }
		ports += RSDPortDiscovery.ports()
		ports.append(port_rsd)
		var seen: Set<UInt16> = []
		ports = ports.filter { seen.insert($0).inserted }

		var lastError: IDeviceSwiftError?
		for port in ports {
			address.sin_port = CFSwapInt16HostToBig(port)
			var newAdapter: AdapterHandle?
			var newHandshake: RsdHandshakeHandle?
			let error = withUnsafePointer(to: &address) {
				$0.withMemoryRebound(to: idevice_sockaddr.self, capacity: 1) { ptr in
					tunnel_create_rppairing(
						ptr,
						socklen_t(MemoryLayout<sockaddr_in>.size),
						"PPSign-JIT",
						pairingFile,
						nil,
						nil,
						&newAdapter,
						&newHandshake
					)
				}
			}
			if let error {
				Logger.heartbeat.error("JIT RSD tunnel on port \(port) failed: \(error.pointee.code)")
				lastError = IDeviceSwiftError(error)
				idevice_error_free(error)
				continue
			}
			guard let newAdapter, let newHandshake else {
				throw RustEngineError(message: "RSD tunnel returned no handles")
			}
			Self._rsdPort = port
			let route = "loopback VPN \(ipAddress):\(port)"
			_logDirect("JIT RSD tunnel up via \(route)")
			return DedicatedRSDTunnel(adapter: newAdapter, handshake: newHandshake, route: route, direct: false)
		}
		throw lastError ?? IDeviceSwiftError(message: "Cannot create RSD tunnel")
	}

	/// Opens the VPN-free RSD tunnel: a lo0-bound dual-stack socket to this
	/// iPhone's own lockdownd:62078 (the same socket treatment
	/// `DirectLockdownTransport` uses) and the CoreDeviceProxy chain from that
	/// socket to the RSD handshake. No pairing record is read: the socket is
	/// the transport and the RSD services authenticate as over the VPN route.
	private func _openDirectLockdownTunnel() throws -> (adapter: AdapterHandle, handshake: RsdHandshakeHandle, route: String) {
		let interfaces = DirectLockdownTransport.localInterfaces()
		guard !interfaces.isEmpty else {
			_logDirectFailure("Direct lockdown: no active Wi-Fi or hotspot interface")
			throw IDeviceSwiftError(message: String.localized("No active Wi-Fi or hotspot interface"))
		}

		var opened: (interface: DirectLockdownTransport.LocalInterface, fd: Int32)?
		var lastFailure = "Connection failed"
		for interface in interfaces {
			switch DirectLockdownTransport.openSocket(interface: interface) {
			case .success(let fd):
				opened = (interface, fd)
			case .failure(let error):
				lastFailure = "\(interface.name) \(interface.address): \(error.message)"
				_logDirectFailure("Direct lockdown: no connection over \(interface.name) (\(interface.address)): \(error.message)")
			}
			if opened != nil { break }
		}
		guard let opened else {
			throw IDeviceSwiftError(message: lastFailure)
		}

		// idevice_from_fd works on a duplicate, so this descriptor stays ours;
		// it hangs up when the tunnel isn't up in time and is closed either way.
		let limit = _SetupLimit(closing: opened.fd, after: 10)
		defer { limit.end() }
		_logDirect("Direct lockdown: socket to lockdownd:62078 over \(opened.interface.name) (\(opened.interface.address)), no VPN")

		var device: OpaquePointer?
		let fdError = "PPSign-Direct".withCString { label in
			idevice_from_fd(opened.fd, label, &device)
		}
		try Self._checkStep(fdError, "idevice_from_fd")
		guard let device else { throw RustEngineError(message: "idevice handle from fd was null") }

		var proxy: OpaquePointer?
		try Self._checkStep(core_device_proxy_new(device, &proxy), "CoreDeviceProxy")
		guard let proxy else { throw RustEngineError(message: "CoreDeviceProxy handle was null") }
		var proxyOwned = true
		defer { if proxyOwned { core_device_proxy_free(proxy) } }

		var rsdPort: UInt16 = 0
		try Self._checkStep(core_device_proxy_get_server_rsd_port(proxy, &rsdPort), "RSD port")

		var newAdapter: OpaquePointer?
		try Self._checkStep(core_device_proxy_create_tcp_adapter(proxy, &newAdapter), "CoreDeviceProxy adapter")
		proxyOwned = false
		guard let newAdapter else { throw RustEngineError(message: "CoreDeviceProxy adapter was null") }
		var adapterOwned = true
		defer { if adapterOwned { adapter_free(newAdapter) } }

		var stream: OpaquePointer?
		try Self._checkStep(adapter_connect(newAdapter, rsdPort, &stream), "RSD stream")
		guard let stream else { throw RustEngineError(message: "RSD stream was null") }
		var streamOwned = true
		defer { if streamOwned { idevice_stream_free(stream) } }

		var newHandshake: OpaquePointer?
		try Self._checkStep(rsd_handshake_new(stream, &newHandshake), "RSD handshake")
		streamOwned = false
		guard let newHandshake else { throw RustEngineError(message: "RSD handshake was null") }

		adapterOwned = false
		let route = "\(opened.interface.name) \(opened.interface.address) (RSD port \(rsdPort))"
		_logDirect("Direct lockdown: tunnel up over CoreDeviceProxy, \(route)")
		return (newAdapter, newHandshake, route)
	}

	private static func _checkStep(_ error: UnsafeMutablePointer<IdeviceFfiError>?, _ step: String) throws {
		guard let error else { return }
		let description = Self._describeFfiError(error)
		idevice_error_free(error)
		throw IDeviceSwiftError(message: "\(step): \(description)")
	}

	private func _stopSharedRSDHeartbeat() {
		Self._rsdHeartbeatLock.lock()
		let heartbeat = Self._rsdHeartbeat
		Self._rsdHeartbeat = nil
		Self._rsdHeartbeatLock.unlock()
		heartbeat?.stop()
	}

	/// Starts answering the heartbeat over an RSD tunnel. Returns nil (logged)
	/// when it doesn't start; the tunnel is still usable without it, briefly.
	func _startRSDHeartbeat(adapter: AdapterHandle, handshake: RsdHandshakeHandle, label: String) -> RSDHeartbeat? {
		var client: HeartbeatClientHandle?
		if let error = heartbeat_connect_rsd(adapter, handshake, &client) {
			let description = Self._describeFfiError(error)
			idevice_error_free(error)
			_logDirectFailure("\(label): heartbeat_connect_rsd failed: \(description)")
			return nil
		}
		guard let client else { return nil }
		return RSDHeartbeat(client: client, label: label)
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

	/// Info about the cached direct provider, for step logging.
	func directRouteInfo() -> (interface: String, address: String, heartbeatActive: Bool)? {
		directProviderLock.lock()
		defer { directProviderLock.unlock() }
		guard let directInterfaceName, let directProviderAddress else { return nil }
		return (directInterfaceName, directProviderAddress, isDirectHeartbeatActive)
	}

	/// Whether a direct-lockdown heartbeat connection is currently established.
	var isDirectHeartbeatActive: Bool {
		directHeartbeatLock.lock()
		defer { directHeartbeatLock.unlock() }
		return directHeartbeatActive
	}

	/// Writes important direct-lockdown / heartbeat milestones to OSLog and
	/// the in-app log file so a failed install can be diagnosed on-device.
	private func _logDirect(_ message: String) {
		Logger.heartbeat.info("\(message, privacy: .public)")
		FileLogger.log(message, category: "heartbeat")
	}

	private func _logDirectFailure(_ message: String) {
		Logger.heartbeat.error("\(message, privacy: .public)")
		FileLogger.error(message, category: "heartbeat")
	}

	private static func _describeFfiError(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
		let message = error.pointee.message.map { String(cString: $0) } ?? ""
		return "code=\(error.pointee.code) subCode=\(error.pointee.sub_code) message=\(message)"
	}

	private static func _elapsedMilliseconds(since start: TimeInterval) -> Int {
		Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
	}

	/// Drops the cached direct provider and invalidates its heartbeat loop, if any.
	/// The heartbeat loop notices the session change on its next iteration and
	/// frees its own client handle. Caller must hold `directProviderLock`.
	private func _releaseDirectProviderLocked() {
		if let directProvider {
			idevice_provider_free(directProvider)
		}
		directProvider = nil
		directProviderAddress = nil
		directInterfaceName = nil

		directHeartbeatLock.lock()
		directHeartbeatSession &+= 1
		directHeartbeatActive = false
		directHeartbeatLock.unlock()
	}

	/// Returns a Classic provider that dials this device's lockdownd directly
	/// over the local Wi-Fi/hotspot interface, without a relay or loopback VPN.
	/// Reuses the cached provider while the interface address is unchanged and
	/// rebuilds it when the address changes (e.g. switching networks).
	///
	/// iOS treats direct local-network connections as remote hosts and drops
	/// newly opened services unless a `com.apple.mobile.heartbeat` (Marco ↔ Polo)
	/// session is alive. The heartbeat is connected synchronously before the
	/// provider is returned, then kept alive on its own background thread.
	func ensureDirectProvider() -> TcpProviderHandle? {
		directProviderLock.lock()
		defer { directProviderLock.unlock() }

		guard let interface = DirectLockdownTransport.bestInterface() else {
			_logDirectFailure("Direct lockdown: no available network interface")
			_releaseDirectProviderLocked()
			return nil
		}

		if let directProvider, directProviderAddress == interface.address {
			if isDirectHeartbeatActive {
				_logDirect("Direct lockdown: reusing provider via \(interface.name) (\(interface.address)), direct heartbeat active")
				return directProvider
			}
			// The previous heartbeat dropped; reconnect it before handing the
			// cached provider out again. Only do this once the old loop is gone.
			_logDirect("Direct lockdown: reusing provider via \(interface.name) (\(interface.address)), direct heartbeat inactive; reconnecting heartbeat")
			if startDirectHeartbeat(provider: directProvider, interface: interface) {
				return directProvider
			}
			_releaseDirectProviderLocked()
			return nil
		}

		if let directProvider {
			_logDirect("Direct lockdown: interface changed \(directInterfaceName ?? "?") (\(directProviderAddress ?? "?")) -> \(interface.name) (\(interface.address)), rebuilding provider")
		}
		_releaseDirectProviderLocked()

		guard let pairingFile = getPairing() else {
			_logDirectFailure("Direct lockdown: no Classic pairing file available")
			return nil
		}

		var newProvider: TcpProviderHandle?
		let providerStart = ProcessInfo.processInfo.systemUptime
		let error = si_direct_lockdown_provider_new(interface.address, pairingFile, "PPSign-Direct", &newProvider)
		if let error {
			// The pairing file is only consumed on success.
			idevice_pairing_file_free(pairingFile)
			let description = Self._describeFfiError(error)
			_logDirectFailure("Direct lockdown: si_direct_lockdown_provider_new failed via \(interface.name) (\(interface.address)) \(description)")
			idevice_error_free(error)
			return nil
		}
		guard let newProvider else {
			idevice_pairing_file_free(pairingFile)
			_logDirectFailure("Direct lockdown: si_direct_lockdown_provider_new returned no provider")
			return nil
		}
		_logDirect("Direct lockdown: provider built via \(interface.name) (\(interface.address)) in \(Self._elapsedMilliseconds(since: providerStart))ms")

		directProvider = newProvider
		directProviderAddress = interface.address
		directInterfaceName = interface.name

		guard startDirectHeartbeat(provider: newProvider, interface: interface) else {
			_releaseDirectProviderLocked()
			return nil
		}
		_logDirect("Direct lockdown: provider ready via \(interface.name) (\(interface.address)) with direct heartbeat")
		return newProvider
	}

	/// Connects the direct heartbeat synchronously, then runs the Marco ↔ Polo
	/// loop on a dedicated background thread that owns `client`.
	/// Caller must hold `directProviderLock`.
	private func startDirectHeartbeat(
		provider: TcpProviderHandle,
		interface: DirectLockdownTransport.LocalInterface
	) -> Bool {
		directHeartbeatLock.lock()
		directHeartbeatSession &+= 1
		let session = directHeartbeatSession
		directHeartbeatActive = false
		directHeartbeatLock.unlock()

		var client: HeartbeatClientHandle?
		let connectStart = ProcessInfo.processInfo.systemUptime
		let connectError = heartbeat_connect(provider, &client)
		if let connectError {
			let description = Self._describeFfiError(connectError)
			_logDirectFailure("Direct heartbeat: heartbeat_connect failed via \(interface.name) (\(interface.address)) \(description)")
			idevice_error_free(connectError)
			return false
		}
		guard let client else {
			_logDirectFailure("Direct heartbeat: heartbeat_connect returned no client via \(interface.name) (\(interface.address))")
			return false
		}

		directHeartbeatLock.lock()
		directHeartbeatActive = true
		directHeartbeatLock.unlock()
		_logDirect("Direct heartbeat: established via \(interface.name) (\(interface.address)), heartbeat_connect \(Self._elapsedMilliseconds(since: connectStart))ms")

		// The loop thread owns the client handle and frees it after exiting.
		let thread = Thread { [weak self] in
			guard let self else {
				heartbeat_client_free(client)
				return
			}
			self._runDirectHeartbeatLoop(
				client: client,
				session: session,
				interface: interface
			)
		}
		thread.name = "idevice-direct-heartbeat"
		thread.qualityOfService = .background
		directHeartbeatThread = thread
		thread.start()
		return true
	}

	/// Marco ↔ Polo loop for the direct lockdown heartbeat. Runs on its own
	/// thread, which is the only one that touches or frees `client` after
	/// `startDirectHeartbeat` hands it over.
	private func _runDirectHeartbeatLoop(
		client: HeartbeatClientHandle,
		session: UInt64,
		interface: DirectLockdownTransport.LocalInterface
	) {
		var currentInterval: UInt64 = 15
		var marcoCount = 0
		defer {
			heartbeat_client_free(client)
			directHeartbeatLock.lock()
			if directHeartbeatSession == session {
				directHeartbeatActive = false
			}
			let current = directHeartbeatSession
			directHeartbeatLock.unlock()
			_logDirect("Direct heartbeat: loop ended session=\(session) currentSession=\(current) marcos=\(marcoCount)")
		}

		while true {
			let isCurrent: Bool = {
				directHeartbeatLock.lock()
				defer { directHeartbeatLock.unlock() }
				return directHeartbeatSession == session
			}()
			if !isCurrent {
				_logDirect("Direct heartbeat: session \(session) superseded, stopping loop")
				return
			}

			var nextInterval: UInt64 = 0
			let marcoStart = ProcessInfo.processInfo.systemUptime
			let marcoResult = heartbeat_get_marco(client, currentInterval, &nextInterval)
			if let marcoResult {
				let description = Self._describeFfiError(marcoResult)
				_logDirectFailure("Direct heartbeat: heartbeat_get_marco failed via \(interface.name) (\(interface.address)) after \(Self._elapsedMilliseconds(since: marcoStart))ms \(description)")
				idevice_error_free(marcoResult)
				return
			}
			marcoCount += 1
			if marcoCount == 1 {
				_logDirect("Direct heartbeat: first Marco received via \(interface.name) (\(interface.address)) interval=\(nextInterval) after \(Self._elapsedMilliseconds(since: marcoStart))ms")
			}

			currentInterval = nextInterval + 5

			let poloStart = ProcessInfo.processInfo.systemUptime
			let poloResult = heartbeat_send_polo(client)
			if let poloResult {
				let description = Self._describeFfiError(poloResult)
				_logDirectFailure("Direct heartbeat: heartbeat_send_polo failed via \(interface.name) (\(interface.address)) after \(Self._elapsedMilliseconds(since: poloStart))ms \(description)")
				idevice_error_free(poloResult)
				return
			}
		}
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
		
		if let result {
			Logger.heartbeat.error("Failed to create TCP provider: \(Self._describeFfiError(result))")
			completion(result.pointee)
			idevice_error_free(result)
			return
		}
		
		var heartbeatClient: HeartbeatClientHandle?
		let hbConnectResult = heartbeat_connect(provider, &heartbeatClient)
		
		if let hbConnectResult {
			Logger.heartbeat.error("Failed to start heartbeat client (vpn \(self.ipAddress):\(self.port)): \(Self._describeFfiError(hbConnectResult))")
			idevice_error_free(hbConnectResult)
			completion(nil)
			return
		}
		
		Logger.heartbeat.info("Heartbeat (vpn) connected via \(self.ipAddress, privacy: .public):\(self.port)")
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

			if let marcoResult {
				Logger.heartbeat.error("heartbeat_get_marco failed (vpn): \(Self._describeFfiError(marcoResult))")
				idevice_error_free(marcoResult)
				heartbeat_client_free(heartbeatClient)
				return
			}

			DispatchQueue.main.async {
				NotificationCenter.default.post(name: .heartbeat, object: nil)
			}

			currentInterval = nextInterval + 5

			let poloResult = heartbeat_send_polo(heartbeatClient)

			if let poloResult {
				Logger.heartbeat.error("heartbeat_send_polo failed (vpn): \(Self._describeFfiError(poloResult))")
				idevice_error_free(poloResult)
				heartbeat_client_free(heartbeatClient)
				return
			}
		}

		heartbeat_client_free(heartbeatClient)
	}
}

/// Hangs up on a direct lockdown socket whose tunnel isn't up in time, and
/// closes it whichever way the tunnel ends (idevice works on its own duplicate).
private final class _SetupLimit {
	private var fd: Int32?
	private var active = true
	private let lock = NSLock()

	init(closing fd: Int32, after seconds: TimeInterval) {
		self.fd = fd
		DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [self] in
			lock.lock()
			let shouldShutdown = active
			active = false
			let current = self.fd
			lock.unlock()
			if shouldShutdown, let current { _ = shutdown(current, SHUT_RDWR) }
		}
	}

	func end() {
		lock.lock()
		active = false
		let current = fd
		fd = nil
		lock.unlock()
		if let current { close(current) }
	}
}
