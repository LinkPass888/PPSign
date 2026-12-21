//
//  RustEngineSupport.swift
//  PPSign
//
//  Support types for the Rust engine shim, ported from IDeviceKit
//  (MIT, Copyright (c) 2025 khcrysalis) when PPSign moved pairing and
//  installation onto the unified Rust FFI (SideInstallerFFI).
//

import Foundation
import OSLog

extension Logger {
	static let heartbeat = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "Heartbeat")
}

extension Notification.Name {
	static let heartbeat = Notification.Name("FR.heartBeat")
	static let heartbeatInvalidHost = Notification.Name("FR.heartBeatInvalidHost")
}
