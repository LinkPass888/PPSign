//
//  RSDHeartbeat.swift
//  PPSign
//
//  Answers the device's heartbeat over an RSD tunnel
//  (`com.apple.mobile.heartbeat.shim.remote`). iOS closes an RSD tunnel
//  (direct lockdown / CoreDeviceProxy, or a debugger session over RPPairing)
//  shortly after its heartbeat stops, which would leave an attached app
//  frozen at its next JIT request.
//

import Foundation
import SideInstallerFFI

final class RSDHeartbeat: @unchecked Sendable {
	private let client: HeartbeatManager.HeartbeatClientHandle
	private let label: String
	private let lock = NSLock()
	private var stopped = false

	/// Takes ownership of `client` and starts answering on its own thread,
	/// which frees the client when it exits.
	init(client: HeartbeatManager.HeartbeatClientHandle, label: String) {
		self.client = client
		self.label = label
		let thread = Thread { [self] in run() }
		thread.name = "ppsign.rsd-heartbeat"
		thread.qualityOfService = .userInitiated
		thread.start()
	}

	/// Stops answering. The thread notices at its next Marco (at most about
	/// 15 s later) or when the tunnel closes under it.
	func stop() {
		lock.lock()
		stopped = true
		lock.unlock()
	}

	private var isStopped: Bool {
		lock.lock()
		defer { lock.unlock() }
		return stopped
	}

	private func run() {
		defer {
			heartbeat_client_free(client)
			FileLogger.log("\(label): ended", category: "heartbeat")
		}
		var wait: UInt64 = 15
		var answered = false
		while !isStopped {
			var interval: UInt64 = 0
			if let error = heartbeat_get_marco(client, wait, &interval) {
				let code = error.pointee.code
				let subCode = error.pointee.sub_code
				let message = error.pointee.message.map { String(cString: $0) } ?? ""
				idevice_error_free(error)
				if isStopped { return }
				// A late Marco, or a device going to sleep, doesn't end the
				// heartbeat. The connection closing does.
				if code == 100 {
					if subCode == 1 {
						FileLogger.log("\(label): device is going to sleep", category: "heartbeat")
					}
					continue
				}
				FileLogger.log("\(label): ended (\(message) code=\(code) sub=\(subCode))", category: "heartbeat")
				return
			}
			if isStopped { return }
			if let error = heartbeat_send_polo(client) {
				let message = error.pointee.message.map { String(cString: $0) } ?? ""
				idevice_error_free(error)
				FileLogger.log("\(label): polo failed (\(message))", category: "heartbeat")
				return
			}
			if !answered {
				answered = true
				FileLogger.log("\(label): answering (interval \(interval)s)", category: "heartbeat")
			}
			wait = interval + 5
		}
	}
}
