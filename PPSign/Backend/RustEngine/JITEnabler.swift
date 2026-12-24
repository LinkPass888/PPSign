//
//  JITEnabler.swift
//  PPSign
//
//  Opens an app under debugserver with JIT on, following SideInstaller's
//  proven JIT session: a dedicated RSD tunnel of its own, keep-alive while
//  attached, sturdier attach, and following LiveContainer's exit-45 relaunch.
//

import Foundation
import SideInstallerFFI

enum JITEnabler {
	@MainActor
	static func enable(
		bundleID: String,
		name: String,
		onProgress: @escaping @Sendable (JITProgressStep) -> Void = { _ in }
	) async throws {
		let mode = JITMode.mode(for: bundleID)
		let proto = JITApps.resolve(mode, appName: name)
		let keepAlive = JITKeepAlive()
		keepAlive.start()
		do {
			try await Task.detached(priority: .userInitiated) {
				try _enable(bundleID: bundleID, name: name, proto: proto, onProgress: onProgress)
			}.value
		} catch {
			FileLogger.error("JIT: \(name) failed: \(_describe(error))", category: "jit")
			keepAlive.stop()
			throw error
		}
		keepAlive.stop()
	}

	private nonisolated static func _enable(
		bundleID: String,
		name: String,
		proto: JITProtocol,
		onProgress: @escaping @Sendable (JITProgressStep) -> Void
	) throws {
		FileLogger.log(
			"JIT: start \(name) (\(bundleID)) mode=\(proto.name) device=\(_machine()) iOS=\(ProcessInfo.processInfo.operatingSystemVersionString) TXM=\(JITDevice.preparesRegions)",
			category: "jit"
		)

		// The session's RSD handshake lists the device's services, and
		// debugproxy only appears in it once the Developer Disk Image is on.
		try JITDeveloperDiskImage.prepare(onProgress: onProgress)
		onProgress(.launchingApp)

		let session = try JITSession()
		defer { session.close() }
		FileLogger.log("JIT: tunnel up (\(session.route))", category: "jit")

		try session.connectDVT()
		let pid = try session.launchSuspended(bundleID: bundleID)
		FileLogger.log("JIT: launched \(name) suspended (PID \(pid))", category: "jit")

		var proxy: OpaquePointer
		do {
			proxy = try session.openInitialProxy()
			try _startWithoutAck(proxy, name: name)
			try _attach(pid: pid, proxy: proxy, name: name)
		} catch {
			// A launched but never attached app stays suspended; kill it so
			// it doesn't sit frozen on a black screen.
			session.terminate(pid: pid, name: name)
			throw error
		}
		FileLogger.log("JIT: attached to \(name)", category: "jit")

		guard proto.staysAttached else {
			_ = try? _command(proxy, "D")
			FileLogger.log("JIT: detached \(name)", category: "jit")
			return
		}

		session.startHeartbeatIfNeeded()
		let original = try? session.runningProcesses().first { $0.pid == pid }
		if original != nil { session.prepareSpare() }

		var relaunches = 0
		while true {
			let end = try _serve(proxy, proto: proto, name: name, canRelaunch: original != nil)
			guard case .relaunched = end else { return }
			guard relaunches < 8, let original else {
				FileLogger.log("JIT: \(name) exited 45 but relaunch limit reached or process unknown; stopping", category: "jit")
				return
			}
			guard let found = _waitForRelaunch(session, original: original) else {
				FileLogger.log("JIT: no new copy of \(name) started within 4 s", category: "jit")
				return
			}
			relaunches += 1
			proxy = try session.freshProxy()
			try _startWithoutAck(proxy, name: name)
			try _attach(pid: found.pid, proxy: proxy, name: name)
			FileLogger.log("JIT: attached to new copy of \(name) (PID \(found.pid), relaunch \(relaunches))", category: "jit")
			session.prepareSpare()
		}
	}

	// MARK: - Attach

	private nonisolated static func _startWithoutAck(_ proxy: OpaquePointer, name: String) throws {
		do {
			try _check(debug_proxy_send_ack(proxy))
			try _check(debug_proxy_send_ack(proxy))
			let answer = try _command(proxy, "QStartNoAckMode")
			if answer != "OK" {
				FileLogger.log("JIT: debugserver answered QStartNoAckMode with \(answer.isEmpty ? "nothing" : answer)", category: "jit")
			}
		} catch {
			FileLogger.log("JIT: QStartNoAckMode failed (\(_describe(error))); going on", category: "jit")
		}
		debug_proxy_set_ack_mode(proxy, 0)
	}

	private nonisolated static func _attach(pid: UInt64, proxy: OpaquePointer, name: String) throws {
		let command = "vAttach;\(String(pid, radix: 16))"
		for attempt in 1...2 {
			var answer = try _command(proxy, command)
			answer = try _readPastOutput(proxy, answer)
			if let stop = _StopReply(answer) {
				switch stop.reason {
				case .signal:
					return
				case .exited, .killed:
					throw RustEngineError(message: "debugserver couldn't attach to \(name) (\(answer))")
				}
			}
			if answer.hasPrefix("E") || answer.isEmpty {
				FileLogger.log("JIT: attach answered \(answer.isEmpty ? "nothing" : answer) (attempt \(attempt))", category: "jit")
				if attempt == 1 {
					Thread.sleep(forTimeInterval: 0.5)
					continue
				}
				throw RustEngineError(message: "debugserver couldn't attach to \(name) (\(answer.isEmpty ? "no answer" : answer))")
			}
			FileLogger.log("JIT: attach answered \(answer.prefix(40)); going on", category: "jit")
			return
		}
	}

	private nonisolated static func _readPastOutput(_ proxy: OpaquePointer, _ start: String) throws -> String {
		var answer = start
		while answer.hasPrefix("O"), answer != "OK" {
			answer = try _readResponse(proxy)
		}
		return answer
	}

	// MARK: - Serving

	private enum _ServeEnd {
		case ended
		case relaunched
	}

	private nonisolated static func _serve(
		_ proxy: OpaquePointer, proto: JITProtocol, name: String, canRelaunch: Bool
	) throws -> _ServeEnd {
		var regionsLeft = Int.max
		if case .legacy(let regions) = proto { regionsLeft = regions }
		var unreadable = 0
		var answer = try _resume(proxy, "c")
		while true {
			guard let stop = _StopReply(answer) else {
				unreadable += 1
				guard unreadable < 5 else {
					throw RustEngineError(message: "debugserver answered “\(answer.prefix(40))”")
				}
				FileLogger.log("JIT: debugserver answered “\(answer.prefix(40))”; continuing", category: "jit")
				answer = try _resume(proxy, "c")
				continue
			}
			unreadable = 0
			switch stop.reason {
			case .exited(let status):
				if status == 45, canRelaunch {
					FileLogger.log("JIT: \(name) exited 45 (relaunching itself to open an app); looking for the new copy", category: "jit")
					return .relaunched
				}
				FileLogger.log("JIT: \(name) quit (status \(status))", category: "jit")
				return .ended
			case .killed:
				FileLogger.log("JIT: \(name) ended on a signal", category: "jit")
				return .ended
			case .signal(let signal):
				switch try _act(proxy, stop: stop, signal: signal, proto: proto, regionsLeft: &regionsLeft, name: name) {
				case .resume:
					answer = try _resume(proxy, "c")
				case .pass(let sig, let thread):
					answer = try _resume(proxy, "vCont;S\(String(format: "%02x", sig)):\(thread)")
				case .detach:
					_ = try? _command(proxy, "D")
					FileLogger.log("JIT: detached from \(name) after serving", category: "jit")
					return .ended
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
		proto: JITProtocol, regionsLeft: inout Int, name: String
	) throws -> _Action {
		guard let thread = stop.thread,
		      let pc = try _register(proxy, stop: stop, thread: thread, number: 32),
		      let immediate = try _brkImmediate(proxy, pc: pc)
		else { return _pass(signal, thread: stop.thread ?? "") }
		switch proto {
		case .detach:
			return .detach
		case .universal:
			return try _universal(proxy, stop: stop, thread: thread, immediate: immediate, pc: pc, signal: signal, name: name)
		case .legacy:
			guard immediate == 0x69 else { return _pass(signal, thread: thread) }
			let address = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			if address != 0 {
				try _prepareRegion(proxy, address: address, size: size, name: name)
			} else {
				FileLogger.log("JIT: \(name) asked for a region at address 0; skipped", category: "jit")
			}
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			regionsLeft -= 1
			return regionsLeft > 0 ? .resume : .detach
		case .geode:
			return try _geode(proxy, stop: stop, thread: thread, immediate: immediate, pc: pc, signal: signal, name: name)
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
		immediate: UInt16, pc: UInt64, signal: UInt8, name: String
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
					guard !answer.hasPrefix("E"), let allocated = UInt64(answer, radix: 16), allocated != 0 else {
						FileLogger.log("JIT: debugserver couldn't allocate \(size) bytes for \(name) (\(answer.isEmpty ? "no answer" : answer))", category: "jit")
						return .resume
					}
					address = allocated
				}
				try _prepareRegion(proxy, address: address, size: size, name: name)
				try _setRegister(proxy, thread: thread, number: 0, value: address)
				return .resume
			default:
				FileLogger.log("JIT: \(name) made unknown JIT call \(call); skipped", category: "jit")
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
		immediate: UInt16, pc: UInt64, signal: UInt8, name: String
	) throws -> _Action {
		switch immediate {
		case 0x69:
			let address = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			try _prepareRegion(proxy, address: address, size: size > 0 ? size : 0x10000, name: name)
			try _setRegister(proxy, thread: thread, number: 32, value: pc &+ 4)
			return .resume
		case 0x70:
			let destination = try _register(proxy, stop: stop, thread: thread, number: 0) ?? 0
			let source = try _register(proxy, stop: stop, thread: thread, number: 1) ?? 0
			let size = try _register(proxy, stop: stop, thread: thread, number: 2) ?? 0
			if size <= 0x40_0000 {
				try _copyCode(proxy, from: source, to: destination, size: size, name: name)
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

	private nonisolated static func _copyCode(
		_ proxy: OpaquePointer, from source: UInt64, to destination: UInt64, size: UInt64, name: String
	) throws {
		let chunk: UInt64 = 0x4000
		var offset: UInt64 = 0
		while offset < size {
			let length = min(chunk, size - offset)
			let bytes = try _command(proxy, "m\(String(source &+ offset, radix: 16)),\(String(length, radix: 16))")
			guard bytes.utf8.count == Int(length) * 2, bytes.allSatisfy(\.isHexDigit) else {
				FileLogger.log("JIT: couldn't read \(name)'s code at 0x\(String(source &+ offset, radix: 16)); copy stopped", category: "jit")
				return
			}
			let written = try _command(proxy, "M\(String(destination &+ offset, radix: 16)),\(String(length, radix: 16)):\(bytes)")
			guard written == "OK" else {
				FileLogger.log("JIT: couldn't write \(name)'s code at 0x\(String(destination &+ offset, radix: 16)) (\(written.isEmpty ? "no answer" : written)); copy stopped", category: "jit")
				return
			}
			offset += length
		}
	}

	/// Readies a region for the app to run code from: writes one byte (0x69)
	/// at the start of every 16 KB page, 128 writes per round as StikDebug and
	/// SideInstaller do.
	private nonisolated static func _prepareRegion(
		_ proxy: OpaquePointer, address: UInt64, size: UInt64, name: String
	) throws {
		guard size > 0 else { return }
		guard size <= 0x8000_0000, address <= UInt64.max - size else {
			FileLogger.log("JIT: \(name) asked for \(size) bytes at 0x\(String(address, radix: 16)); skipped", category: "jit")
			return
		}
		let pageSize: UInt64 = 16_384
		let pages = Int((size + pageSize - 1) / pageSize)
		var refused = 0
		var first = 0
		while first < pages {
			let count = min(128, pages - first)
			var packets = ""
			for page in first..<first + count {
				packets += _frame("M\(String(address + UInt64(page) * pageSize, radix: 16)),1:69")
			}
			try _sendRaw(proxy, Array(packets.utf8))
			for _ in 0..<count {
				if try _readResponse(proxy) != "OK" { refused += 1 }
			}
			first += count
		}
		let refusal = refused > 0 ? ", \(refused) refused" : ""
		FileLogger.log("JIT: prepared \(size) bytes at 0x\(String(address, radix: 16)) for \(name) (\(pages) pages\(refusal))", category: "jit")
	}

	// MARK: - Relaunch

	private nonisolated static func _waitForRelaunch(
		_ session: JITSession, original: JITSession.RunningProcess
	) -> JITSession.RunningProcess? {
		let deadline = Date().addingTimeInterval(4)
		var found: JITSession.RunningProcess?
		while found == nil, Date() < deadline {
			found = (try? session.runningProcesses())?.first { candidate in
				candidate.pid != original.pid
					&& (original.path.isEmpty ? candidate.name == original.name : candidate.path == original.path)
			}
			if found == nil { Thread.sleep(forTimeInterval: 0.03) }
		}
		return found
	}

	// MARK: - GDB remote protocol

	private nonisolated static func _frame(_ data: String) -> String {
		"$\(data)#\(_hexByte(data.utf8.reduce(UInt8(0)) { $0 &+ $1 }))"
	}

	private nonisolated static func _hexByte(_ value: UInt8) -> String {
		let digits = String(value, radix: 16)
		return digits.count == 1 ? "0" + digits : digits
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
		let answer = try _command(proxy, "P\(String(number, radix: 16))=\(hex);thread:\(thread);")
		if answer != "OK" {
			FileLogger.log("JIT: debugserver didn't set register \(number) (\(answer.isEmpty ? "no answer" : answer))", category: "jit")
		}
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
		let answer = try _command(proxy, command)
		return try _readPastOutput(proxy, answer)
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

	private nonisolated static func _readResponse(_ proxy: OpaquePointer) throws -> String {
		var response: UnsafeMutablePointer<CChar>?
		try _check(debug_proxy_read_response(proxy, &response))
		guard let response else { return "" }
		defer { idevice_string_free(response) }
		return String(cString: response)
	}

	private nonisolated static func _sendRaw(_ proxy: OpaquePointer, _ bytes: [UInt8]) throws {
		try bytes.withUnsafeBufferPointer { buffer in
			try _check(debug_proxy_send_raw(proxy, buffer.baseAddress, UInt(buffer.count)))
		}
	}

	private nonisolated static func _check(_ error: UnsafeMutablePointer<IdeviceFfiError>?) throws {
		if let error {
			defer { idevice_error_free(error) }
			throw IDeviceSwiftError(error)
		}
	}

	private nonisolated static func _describe(_ error: Error) -> String {
		(error as? LocalizedError)?.errorDescription ?? String(describing: error)
	}

	private nonisolated static func _machine() -> String {
		var size = 0
		sysctlbyname("hw.machine", nil, &size, nil, 0)
		guard size > 0 else { return "?" }
		var model = [CChar](repeating: 0, count: size)
		sysctlbyname("hw.machine", &model, &size, nil, 0)
		return String(cString: model)
	}
}

// MARK: - Dedicated RSD session for one JIT run

final class JITSession {
	struct RunningProcess {
		let pid: UInt64
		let name: String
		let path: String
	}

	let route: String
	private let adapter: HeartbeatManager.AdapterHandle
	private let handshake: HeartbeatManager.RsdHandshakeHandle
	private var heartbeat: RSDHeartbeat?
	private var remoteServer: OpaquePointer?
	private var processControl: OpaquePointer?
	private var deviceInfo: OpaquePointer?
	private var proxy: OpaquePointer?
	private var spare: OpaquePointer?
	private let dvtLock = NSLock()

	init() throws {
		let tunnel = try HeartbeatManager.shared.openDedicatedRSDTunnel()
		adapter = tunnel.adapter
		handshake = tunnel.handshake
		route = tunnel.route
		if tunnel.direct {
			heartbeat = HeartbeatManager.shared._startRSDHeartbeat(
				adapter: tunnel.adapter,
				handshake: tunnel.handshake,
				label: "JIT heartbeat"
			)
		}
	}

	func connectDVT() throws {
		var server: OpaquePointer?
		try Self.check(remote_server_connect_rsd(adapter, handshake, &server), "remote_server_connect_rsd")
		guard let server else { throw RustEngineError(message: "remote server was null") }
		remoteServer = server

		var control: OpaquePointer?
		try Self.check(process_control_new(server, &control), "process_control_new")
		guard let control else { throw RustEngineError(message: "process control was null") }
		processControl = control
	}

	func launchSuspended(bundleID: String) throws -> UInt64 {
		guard let processControl else { throw RustEngineError(message: "process control was null") }
		var pid: UInt64 = 0
		try Self.check(
			process_control_launch_app(processControl, bundleID, nil, 0, nil, 0, true, true, &pid),
			"process_control_launch_app"
		)
		return pid
	}

	func startHeartbeatIfNeeded() {
		guard heartbeat == nil else { return }
		heartbeat = HeartbeatManager.shared._startRSDHeartbeat(
			adapter: adapter,
			handshake: handshake,
			label: "JIT heartbeat"
		)
	}

	func openInitialProxy() throws -> OpaquePointer {
		let new = try openProxy()
		proxy = new
		return new
	}

	/// Frees the previous debug proxy and returns the spare if one was already
	/// opened, otherwise opens a fresh connection.
	func freshProxy() throws -> OpaquePointer {
		if let old = proxy {
			debug_proxy_free(old)
			proxy = nil
		}
		if let spare {
			self.spare = nil
			proxy = spare
			return spare
		}
		let new = try openProxy()
		proxy = new
		return new
	}

	/// Opens a second debugger connection ahead of time (and reads the process
	/// list once on it), so a LiveContainer relaunch is followed at once.
	func prepareSpare() {
		guard spare == nil else { return }
		do {
			let new = try openProxy()
			_ = try? runningProcesses()
			spare = new
		} catch {
			FileLogger.log("JIT: couldn't open a spare debugger connection (\(_describe(error))); relaunch will open one then", category: "jit")
		}
	}

	func runningProcesses() throws -> [RunningProcess] {
		let lock = dvtLock
		lock.lock()
		defer { lock.unlock() }
		guard let remoteServer else { throw RustEngineError(message: "not connected") }
		if deviceInfo == nil {
			var handle: OpaquePointer?
			try Self.check(device_info_new(remoteServer, &handle), "device_info_new")
			deviceInfo = handle
		}
		guard let deviceInfo else { throw RustEngineError(message: "device info was null") }
		var list: UnsafeMutablePointer<UnsafeMutablePointer<IdeviceRunningProcess>?>?
		var count: UInt = 0
		try Self.check(device_info_running_processes(deviceInfo, &list, &count), "device_info_running_processes")
		defer { device_info_running_processes_free(list, count) }
		guard let list else { return [] }
		return (0..<Int(count)).compactMap { index in
			guard let process = list[index]?.pointee else { return nil }
			return RunningProcess(
				pid: UInt64(process.pid),
				name: process.name.map { String(cString: $0) } ?? "",
				path: process.real_app_name.map { String(cString: $0) } ?? ""
			)
		}
	}

	func close() {
		heartbeat?.stop()
		if let spare { debug_proxy_free(spare); self.spare = nil }
		if let proxy { debug_proxy_free(proxy); self.proxy = nil }
		dvtLock.lock()
		if let deviceInfo { device_info_free(deviceInfo); self.deviceInfo = nil }
		if let processControl { process_control_free(processControl); self.processControl = nil }
		if let remoteServer { remote_server_free(remoteServer); self.remoteServer = nil }
		dvtLock.unlock()
		rsd_handshake_free(handshake)
		adapter_free(adapter)
	}

	private func openProxy() throws -> OpaquePointer {
		var new: OpaquePointer?
		if let error = debug_proxy_connect_rsd(adapter, handshake, &new) {
			let message = error.pointee.message.map { String(cString: $0) } ?? ""
			let code = error.pointee.code
			let subCode = error.pointee.sub_code
			idevice_error_free(error)
			if code == 21 {
				// ServiceNotFound: com.apple.internal.dt.remote.debugproxy isn't
				// in the RSD handshake, which takes a mounted DDI (cryptex).
				throw IDeviceSwiftError(
					code,
					message: String.localized("debugserver isn't available on this iPhone yet. Its Developer Disk Image (Cryptex) may not be mounted — turn on the loopback VPN and try again.")
				)
			}
			throw IDeviceSwiftError(message: "debug_proxy_connect_rsd failed (\(message) code=\(code) sub=\(subCode))")
		}
		guard let new else { throw RustEngineError(message: "debug proxy was null") }
		return new
	}

	/// Kills an app that was launched but never attached to, so a failed
	/// attach doesn't leave it suspended on a black screen.
	func terminate(pid: UInt64, name: String) {
		guard let processControl else { return }
		if let error = process_control_kill_app(processControl, pid) {
			let message = error.pointee.message.map { String(cString: $0) } ?? ""
			let code = error.pointee.code
			idevice_error_free(error)
			FileLogger.log("JIT: couldn't kill \(name) (PID \(pid)) after failed attach (code=\(code) \(message))", category: "jit")
		} else {
			FileLogger.log("JIT: killed \(name) (PID \(pid)) after failed attach", category: "jit")
		}
	}

	private static func check(_ error: UnsafeMutablePointer<IdeviceFfiError>?, _ step: String) throws {
		guard let error else { return }
		let message = error.pointee.message.map { String(cString: $0) } ?? ""
		let code = error.pointee.code
		let subCode = error.pointee.sub_code
		idevice_error_free(error)
		throw IDeviceSwiftError(message: "\(step) failed (\(message) code=\(code) sub=\(subCode))")
	}

	private func _describe(_ error: Error) -> String {
		(error as? LocalizedError)?.errorDescription ?? String(describing: error)
	}
}
