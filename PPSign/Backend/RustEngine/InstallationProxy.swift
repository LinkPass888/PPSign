//
//  ConduitInstaller.swift
//  Feather
//
//  Created by samara on 23.04.2025.
//

import Foundation
import SwiftUI
import SideInstallerFFI
import UIKit.UIApplication

public class InstallationProxy: Identifiable, ObservableObject {
	private let _heartbeat = HeartbeatManager.shared
	private let _uuid = UUID().uuidString
	
	typealias AfcClientHandle = OpaquePointer
	typealias AfcFileHandle = OpaquePointer
	typealias InstallationProxyClientHandle = OpaquePointer
	
	@ObservedObject
	public var viewModel: InstallerStatusViewModel
	
	public init(viewModel: InstallerStatusViewModel) {
		self.viewModel = viewModel
	}
	
	public func install(at url: URL, suspend: Bool = false) async throws {
		var afcClient: AfcClientHandle?
		var fileHandle: AfcFileHandle?
		var installproxy: InstallationProxyClientHandle?
		
		try await Task.detached(priority: .utility) {
			let installStart = ProcessInfo.processInfo.systemUptime
			guard FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile()) else {
				FileLogger.error("install: failed reason=no pairing file", category: "install")
				throw IDeviceSwiftError(message: .localized("No pairing file yet. Pair this device or import a pairing file in Advanced first."))
			}
			
			defer {
				afc_client_free(afcClient)
				installation_proxy_client_free(installproxy)
			}
			
			let heartbeat = await self._heartbeat
			
			// Skip the loopback tunnel when lockdownd answers directly on Wi-Fi or hotspot.
			let selectStart = ProcessInfo.processInfo.systemUptime
			let directRequested = heartbeat.shouldUseDirectLockdown()
			let probeMs = Self._elapsedMs(since: selectStart)
			let ensureStart = ProcessInfo.processInfo.systemUptime
			let directProvider: HeartbeatManager.TcpProviderHandle? = directRequested
				? heartbeat.ensureDirectProvider()
				: nil
			let ensureMs = Self._elapsedMs(since: ensureStart)

			let route: String
			if directProvider != nil {
				let info = heartbeat.directRouteInfo()
				let iface = info?.interface ?? "unknown"
				let addr = info?.address ?? "unknown"
				let active = info?.heartbeatActive ?? heartbeat.isDirectHeartbeatActive
				route = "direct interface=\(iface) address=\(addr) heartbeat=\(active ? "active" : "inactive")"
			} else if heartbeat.isRsd {
				route = directRequested ? "rsd (direct unavailable)" : "rsd"
			} else {
				route = directRequested ? "vpn (direct unavailable)" : "vpn"
			}
			FileLogger.log(
				"install: route=\(route) directRequested=\(directRequested) probeMs=\(probeMs) providerMs=\(ensureMs)",
				category: "install"
			)
			
			if directProvider == nil, await !heartbeat.isRsd {
				let socketStatus = heartbeat.checkSocketConnection()
				let socketError = socketStatus.error.map { " error=\($0)" } ?? ""
				FileLogger.log(
					"install: vpn socket reachable=\(socketStatus.isConnected)\(socketError)",
					category: "install"
				)
				guard socketStatus.isConnected else {
					throw IDeviceSwiftError(message: .localized("No pairing file yet. Pair this device or import a pairing file in Advanced first."))
				}
			}
			
			let afcStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: afc_connect start route=\(route)", category: "install")
			if let directProvider {
				if let error = afc_client_connect(directProvider, &afcClient) {
					let description = Self._describeFfiError(error)
					let swiftError = IDeviceSwiftError(error)
					idevice_error_free(error)
					FileLogger.error("install: afc_connect failed route=\(route) \(description)", category: "install")
					throw swiftError
				}
			} else if heartbeat.isRsd {
				do {
					try heartbeat.connectRSD { afc_client_connect_rsd($0, $1, &afcClient) }
				} catch {
					FileLogger.error("install: afc_connect failed route=rsd \(Self._describeError(error))", category: "install")
					throw error
				}
			} else {
				guard let provider = heartbeat.provider else {
					FileLogger.error("install: afc_connect failed route=vpn reason=no TCP provider", category: "install")
					throw IDeviceSwiftError(message: "Cannot find TCP provider")
				}
				
				if let error = afc_client_connect(provider, &afcClient) {
					let description = Self._describeFfiError(error)
					let swiftError = IDeviceSwiftError(message: "Cannot connect to AFC")
					idevice_error_free(error)
					FileLogger.error("install: afc_connect failed route=vpn \(description)", category: "install")
					throw swiftError
				}
			}
			FileLogger.log("install: afc_connect ok route=\(route) \(Self._elapsedMs(since: afcStart))ms", category: "install")
			
			let stagingDir = "PublicStaging"
			
			if let makeDirError = afc_make_directory(afcClient, stagingDir) {
				let description = Self._describeFfiError(makeDirError)
				let swiftError = IDeviceSwiftError(makeDirError)
				idevice_error_free(makeDirError)
				FileLogger.error("install: upload afc_make_directory failed \(description)", category: "install")
				throw swiftError
			}
			
			let remoteDir = "/\(stagingDir)/\(self._uuid).ipa"
			
			if let openError = afc_file_open(afcClient, remoteDir, AfcWrOnly, &fileHandle) {
				let description = Self._describeFfiError(openError)
				let swiftError = IDeviceSwiftError(openError)
				idevice_error_free(openError)
				FileLogger.error("install: upload afc_file_open failed \(description)", category: "install")
				throw swiftError
			}
			
			try await self._updateStatus(with: .sendingPayload)
			
			guard let fileHandle = fileHandle else {
				throw IDeviceSwiftError(message: "Missing File Handle")
			}
			
			// Stream the IPA in fixed-size chunks instead of reading it all into memory.
			let totalSize = Int64(
				((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
			)
			guard totalSize > 0 else {
				FileLogger.error("install: upload failed reason=empty or unreadable IPA", category: "install")
				throw IDeviceSwiftError(message: .localized("The IPA file is empty or unreadable"))
			}
			
			let sourceHandle = try FileHandle(forReadingFrom: url)
			defer { try? sourceHandle.close() }
			
			let uploadStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: upload start bytes=\(totalSize)", category: "install")

			let chunkSize = 8 * 1024 * 1024 // 8 MB
			var totalBytesWritten: Int64 = 0
			var lastReportedProgress = -1.0
			var lastReportTime = Date.distantPast
			
			while true {
				try Task.checkCancellation()
				guard let chunk = try sourceHandle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
				
				let writeError: UnsafeMutablePointer<IdeviceFfiError>? = chunk.withUnsafeBytes { raw in
					guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
					return afc_file_write(fileHandle, base, chunk.count)
				}
				if let writeError {
					let description = Self._describeFfiError(writeError)
					let swiftError = IDeviceSwiftError(writeError)
					idevice_error_free(writeError)
					FileLogger.error(
						"install: upload failed at \(totalBytesWritten)/\(totalSize) bytes \(description)",
						category: "install"
					)
					throw swiftError
				}
				
				totalBytesWritten += Int64(chunk.count)
				
				let progress = Double(totalBytesWritten) / Double(totalSize)
				let now = Date()
				if progress >= 1 || progress - lastReportedProgress >= 0.005 || now.timeIntervalSince(lastReportTime) >= 0.1 {
					lastReportedProgress = progress
					lastReportTime = now
					try await self._updateUploadProgress(with: progress)
				}
			}
			
			if let closeError = afc_file_close(fileHandle) {
				let description = Self._describeFfiError(closeError)
				let swiftError = IDeviceSwiftError(closeError)
				idevice_error_free(closeError)
				FileLogger.error("install: upload afc_file_close failed \(description)", category: "install")
				throw swiftError
			}
			FileLogger.log(
				"install: upload ok bytes=\(totalBytesWritten) \(Self._elapsedMs(since: uploadStart))ms",
				category: "install"
			)
			
			try await self._updateStatus(with: .installing)
			
			let proxyStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: installation_proxy_connect start route=\(route)", category: "install")
			if let directProvider {
				if let error = installation_proxy_connect(directProvider, &installproxy) {
					let description = Self._describeFfiError(error)
					let swiftError = IDeviceSwiftError(error)
					idevice_error_free(error)
					FileLogger.error("install: installation_proxy_connect failed route=\(route) \(description)", category: "install")
					throw swiftError
				}
			} else if heartbeat.isRsd {
				do {
					try heartbeat.connectRSD { installation_proxy_connect_rsd($0, $1, &installproxy) }
				} catch {
					FileLogger.error("install: installation_proxy_connect failed route=rsd \(Self._describeError(error))", category: "install")
					throw error
				}
			} else {
				guard let provider = heartbeat.provider else {
					FileLogger.error("install: installation_proxy_connect failed route=vpn reason=no TCP provider", category: "install")
					throw IDeviceSwiftError(message: "Cannot find TCP provider")
				}
				if let error = installation_proxy_connect(provider, &installproxy) {
					let description = Self._describeFfiError(error)
					let swiftError = IDeviceSwiftError(error)
					idevice_error_free(error)
					FileLogger.error("install: installation_proxy_connect failed route=vpn \(description)", category: "install")
					throw swiftError
				}
			}
			FileLogger.log(
				"install: installation_proxy_connect ok route=\(route) \(Self._elapsedMs(since: proxyStart))ms",
				category: "install"
			)

			let installStepStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: install start route=\(route) suspend=\(suspend)", category: "install")
			
			let installError: UnsafeMutablePointer<IdeviceFfiError>? = remoteDir.withCString { cString in
				let context = Unmanaged.passUnretained(self).toOpaque()
				
				if suspend {
					// Self-install: installd waits for the running copy to
					// go away, so suspend before issuing the request.
					DispatchQueue.main.async {
						UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
					}
				}
				
				return installation_proxy_install_with_callback(
					installproxy,
					cString,
					nil, // options
					Self._installationProgressCallback,
					context
				)
			}
			
			if let installError {
				let description = Self._describeFfiError(installError)
				let swiftError = IDeviceSwiftError(installError)
				idevice_error_free(installError)
				FileLogger.error(
					"install: install failed route=\(route) after \(Self._elapsedMs(since: installStepStart))ms \(description)",
					category: "install"
				)
				throw swiftError
			}
			FileLogger.log(
				"install: install ok route=\(route) \(Self._elapsedMs(since: installStepStart))ms",
				category: "install"
			)
			
			try await Task.sleep(nanoseconds: 350_000_000)
			try await self._updateStatus(with: .completed(.success(())))
			FileLogger.log(
				"install: completed route=\(route) total=\(Self._elapsedMs(since: installStart))ms",
				category: "install"
			)
		}.value
	}
	
	private static func _describeFfiError(_ error: UnsafeMutablePointer<IdeviceFfiError>?) -> String {
		guard let error else { return "no error" }
		let message = error.pointee.message.map { String(cString: $0) } ?? ""
		return "code=\(error.pointee.code) subCode=\(error.pointee.sub_code) message=\(message)"
	}

	private static func _describeError(_ error: Error) -> String {
		"\(type(of: error)): \(error.localizedDescription)"
	}

	private static func _elapsedMs(since start: TimeInterval) -> Int {
		Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
	}

	private func _updateStatus(with status: InstallerStatusViewModel.InstallerStatus) async throws {
		await MainActor.run {
			self.viewModel.status = status
		}
	}
	
	private func _updateUploadProgress(with status: Double) async throws {
		await MainActor.run {
			self.viewModel.uploadProgress = status
		}
	}
	
	nonisolated static private let _installationProgressCallback: @convention(c) (
		UInt64,
		UnsafeMutableRawPointer?
	) -> Void = { progress, context in
		guard let context = context else { return }
		let installer = Unmanaged<InstallationProxy>.fromOpaque(context).takeUnretainedValue()
		Task {
			try? await installer._updateInstallProgress(with: Double(progress) / 100.0)
		}
	}
	
	private func _updateInstallProgress(with status: Double) async throws {
		await MainActor.run {
			self.viewModel.installProgress = status
		}
	}
}
