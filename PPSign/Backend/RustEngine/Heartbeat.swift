//
//  Heartbeat.swift
//  Feather
//
//  Created by samara on 23.04.2025.
//

import Foundation
import UIKit.UIApplication
import Combine
import SideInstallerFFI

// MARK: - Class
// ـ♡ﮩ٨ـ heartbeat ♪₊˚
public class HeartbeatManager {
	static public let shared = HeartbeatManager()
	
	typealias IdevicePairingFile = OpaquePointer
	typealias RpPairingFileHandle = OpaquePointer
	typealias TcpProviderHandle = OpaquePointer
	typealias AdapterHandle = OpaquePointer
	typealias RsdHandshakeHandle = OpaquePointer
	typealias HeartbeatClientHandle = OpaquePointer
	
	public var fileManager = FileManager.default
	var provider: TcpProviderHandle?
	var directProvider: TcpProviderHandle?
	/// The local interface address `directProvider` was built for, so it is
	/// rebuilt when the device switches networks (Wi-Fi ↔ hotspot).
	var directProviderAddress: String?
	/// The local interface name (`en0`, `bridge100`, ...) behind `directProvider`, for logs.
	var directInterfaceName: String?
	let directProviderLock = NSLock()
	/// Dedicated thread running the direct-lockdown heartbeat (Marco ↔ Polo).
	var directHeartbeatThread: Thread?
	/// Bumped whenever the direct provider is rebuilt or its heartbeat is
	/// restarted; the loop thread compares it each iteration and exits when stale.
	var directHeartbeatSession: UInt64 = 0
	/// Whether a direct-lockdown heartbeat connection is currently established.
	var directHeartbeatActive = false
	let directHeartbeatLock = NSLock()
	public var heartbeatThread: Thread?
	
	public var sessionId: UInt32? = nil
	/// Loopback device address, editable in Settings → Advanced.
	public var ipAddress: String { DeviceIPSettings.current }
	public let port: UInt16 = UInt16(LOCKDOWN_PORT)
	public let port_rsd: UInt16 = UInt16(49152)
	
	public let restartLock = NSLock()
	public var isRestartInProgress = false
	public var restartBackoffTime: TimeInterval = 1.0
	public var restartWorkItem: DispatchWorkItem?
	public var firstRun = false
	
	public var cancellable: AnyCancellable? // Combine
	
	// One important note is that if a user gets `InvalidHostID -9` from heartbeat
	// we need to ask them to reimport a fresh pairingfile,
	public init() {
		#if DEBUG
		idevice_init_logger(IdeviceLogLevel.init(3), Disabled, nil)
		#endif
		
		if #available(iOS 17.4, *) {
		} else {
			// On first start, just be a normal run, on second and onwards
			// we force restart it with a different sessionid
			cancellable = NotificationCenter.default
				.publisher(for: UIApplication.willEnterForegroundNotification)
				.receive(on: DispatchQueue.main)
				.sink { notification in
					let forceRestart = self.firstRun
					self.firstRun = true
					self.start(forceRestart)
				}
		}
	}
	
	public var isRsd: Bool {
		if #available(iOS 17.4, *) {
			true
		} else {
			false
		}
	}
	
	/// Returns (idevice) pairing file path
	/// - Returns: `Library/Application Support/pairingFile.plist`
	static public func pairingFile() -> String {
		let url = URL.applicationSupportDirectory.appendingPathComponent("pairingFile.plist")
		try? FileManager.default.createDirectory(
			at: url.deletingLastPathComponent(),
			withIntermediateDirectories: true
		)
		return url.relativePath
	}

	/// Marks the pairing file as excluded from device backups.
	static public func excludePairingFileFromBackup(at path: String) {
		var url = URL(fileURLWithPath: path)
		var values = URLResourceValues()
		values.isExcludedFromBackup = true
		try? url.setResourceValues(values)
	}
}
