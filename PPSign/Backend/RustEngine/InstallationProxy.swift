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
			guard FileManager.default.fileExists(atPath: HeartbeatManager.pairingFile()) else {
				throw IDeviceSwiftError(message: .localized("No pairing file yet. Pair this device or import a pairing file in Advanced first."))
			}
			
			defer {
				afc_client_free(afcClient)
				installation_proxy_client_free(installproxy)
			}
			
			let heartbeat = await self._heartbeat
			
			// Skip the loopback tunnel when lockdownd answers directly on Wi-Fi or hotspot.
			let directProvider: HeartbeatManager.TcpProviderHandle? = heartbeat.shouldUseDirectLockdown()
				? heartbeat.ensureDirectProvider()
				: nil
			
			if directProvider == nil, await !heartbeat.isRsd {
				guard await heartbeat.checkSocketConnection().isConnected else {
					throw IDeviceSwiftError(message: .localized("No pairing file yet. Pair this device or import a pairing file in Advanced first."))
				}
			}
			
			if let directProvider {
				if let error = afc_client_connect(directProvider, &afcClient) {
					defer { idevice_error_free(error) }
					throw IDeviceSwiftError(error)
				}
			} else if heartbeat.isRsd {
				try heartbeat.connectRSD { afc_client_connect_rsd($0, $1, &afcClient) }
			} else {
				guard let provider = heartbeat.provider else {
					throw IDeviceSwiftError(message: "Cannot find TCP provider")
				}
				
				guard afc_client_connect(provider, &afcClient) == nil else {
					throw IDeviceSwiftError(message: "Cannot connect to AFC")
				}
			}
			
			let stagingDir = "PublicStaging"
			
			let afc_make_directory_result =  afc_make_directory(afcClient, stagingDir)
			guard afc_make_directory_result == nil else {
				throw IDeviceSwiftError(afc_make_directory_result)
			}
			
			let remoteDir = "/\(stagingDir)/\(self._uuid).ipa"
			
			let afc_file_open_result = afc_file_open(afcClient, remoteDir, AfcWrOnly, &fileHandle)
			guard afc_file_open_result == nil else {
				throw IDeviceSwiftError(afc_file_open_result)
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
				throw IDeviceSwiftError(message: .localized("The IPA file is empty or unreadable"))
			}
			
			let sourceHandle = try FileHandle(forReadingFrom: url)
			defer { try? sourceHandle.close() }
			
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
					throw IDeviceSwiftError(writeError)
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
			
			let afc_file_close_result = afc_file_close(fileHandle)
			guard afc_file_close_result == nil else {
				throw IDeviceSwiftError(afc_file_close_result)
			}
			
			try await self._updateStatus(with: .installing)
			
			
			if let directProvider {
				if let error = installation_proxy_connect(directProvider, &installproxy) {
					defer { idevice_error_free(error) }
					throw IDeviceSwiftError(error)
				}
			} else if heartbeat.isRsd {
				try heartbeat.connectRSD { installation_proxy_connect_rsd($0, $1, &installproxy) }
			} else {
				guard let provider = heartbeat.provider else {
					throw IDeviceSwiftError(message: "Cannot find TCP provider")
				}
				let installation_proxy_connect_result = installation_proxy_connect(provider, &installproxy)
				guard installation_proxy_connect_result == nil else {
					throw IDeviceSwiftError(installation_proxy_connect_result)
				}
			}
			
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
			
			guard installError == nil else {
				throw IDeviceSwiftError(installError)
			}
			
			try await Task.sleep(nanoseconds: 350_000_000)
			try await self._updateStatus(with: .completed(.success(())))
		}.value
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
