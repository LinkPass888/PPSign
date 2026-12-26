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
		try await Task.detached(priority: .utility) {
			try await self._install(url: url, suspend: suspend)
		}.value
	}
	
	private func _install(url: URL, suspend: Bool) async throws {
		let installStart = ProcessInfo.processInfo.systemUptime
		guard HeartbeatManager.hasAnyPairingFile() else {
			FileLogger.error("install: failed reason=no pairing file", category: "install")
			throw IDeviceSwiftError(message: .localized("No pairing file found. Go to Settings → Installation to import or create one."))
		}
		
		var afcClient: AfcClientHandle?
		var fileHandle: AfcFileHandle?
		var installproxy: InstallationProxyClientHandle?
		
		defer {
			afc_client_free(afcClient)
			installation_proxy_client_free(installproxy)
		}
		
		let heartbeat = _heartbeat
		
		// Check both routes up front: direct lockdown first, then the loopback
		// route, each with its pairing prerequisite. The checks give the log
		// and the final error a specific reason per route.
		let selectStart = ProcessInfo.processInfo.systemUptime
		let directCheck = heartbeat.probeDirectRoute()
		let loopbackCheck = heartbeat.probeLoopbackRoute()
		let probeMs = Self._elapsedMs(since: selectStart)
		FileLogger.log(
			"install: route checks direct=\(directCheck.logText) loopback=\(loopbackCheck.logText) probeMs=\(probeMs)",
			category: "install"
		)
		
		var directReason = directCheck.reason
		var loopbackReason = loopbackCheck.reason
		var pending: [DeviceRoute] = []
		if directCheck.isAvailable { pending.append(.direct) }
		if loopbackCheck.isAvailable { pending.append(.loopback) }
		guard !pending.isEmpty else {
			FileLogger.error(
				"install: failed reason=no available route direct=\(directReason ?? "-") loopback=\(loopbackReason ?? "-")",
				category: "install"
			)
			throw IDeviceSwiftError(message: Self._routeFailureMessage(direct: directReason, loopback: loopbackReason))
		}
		
		// Connect AFC on the first route that answers. A failure while
		// establishing the connection moves on to the other eligible route;
		// failures once the upload starts never switch routes.
		var activeRoute = pending.removeFirst()
		var providerMs = 0
		var connected = false
		while true {
			let connectStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: afc_connect start route=\(activeRoute.rawValue)", category: "install")
			let failure = _openAFC(route: activeRoute, afcClient: &afcClient)
			providerMs = Self._elapsedMs(since: connectStart)
			if failure == nil {
				connected = true
				break
			}
			let reason = failure ?? .localized("Not reachable")
			if activeRoute == .direct { directReason = reason } else { loopbackReason = reason }
			FileLogger.error(
				"install: afc_connect failed route=\(activeRoute.rawValue) reason=\(reason)",
				category: "install"
			)
			guard !pending.isEmpty else { break }
			activeRoute = pending.removeFirst()
		}
		guard connected else {
			FileLogger.error(
				"install: failed reason=no route connected direct=\(directReason ?? "-") loopback=\(loopbackReason ?? "-")",
				category: "install"
			)
			throw IDeviceSwiftError(message: Self._routeFailureMessage(direct: directReason, loopback: loopbackReason))
		}
		
		var route = _routeLabel(activeRoute)
		FileLogger.log(
			"install: route=\(route) directRequested=\(directCheck.isAvailable) probeMs=\(probeMs) providerMs=\(providerMs)",
			category: "install"
		)
		FileLogger.log("install: afc_connect ok route=\(route) \(providerMs)ms", category: "install")
		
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
		
		// The IPA is already on the device, so a failure to connect the
		// installation service can still try the other eligible route once.
		while true {
			let proxyStart = ProcessInfo.processInfo.systemUptime
			FileLogger.log("install: installation_proxy_connect start route=\(route)", category: "install")
			let failure = _openInstallationProxy(route: activeRoute, into: &installproxy)
			if failure == nil {
				FileLogger.log(
					"install: installation_proxy_connect ok route=\(route) \(Self._elapsedMs(since: proxyStart))ms",
					category: "install"
				)
				break
			}
			let reason = failure ?? .localized("Not reachable")
			if activeRoute == .direct { directReason = reason } else { loopbackReason = reason }
			FileLogger.error(
				"install: installation_proxy_connect failed route=\(route) reason=\(reason)",
				category: "install"
			)
			guard !pending.isEmpty else {
				FileLogger.error(
					"install: failed reason=installation proxy unreachable direct=\(directReason ?? "-") loopback=\(loopbackReason ?? "-")",
					category: "install"
				)
				throw IDeviceSwiftError(message: Self._routeFailureMessage(direct: directReason, loopback: loopbackReason))
			}
			activeRoute = pending.removeFirst()
			route = _routeLabel(activeRoute)
			// The upload is finished; the old AFC connection isn't needed for the retry.
			afc_client_free(afcClient)
			afcClient = nil
		}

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
	}
	
	// MARK: - Routes
	
	/// User-facing error listing why each route failed.
	private static func _routeFailureMessage(direct: String?, loopback: String?) -> String {
		HeartbeatManager.routeFailureMessage(
			direct: direct ?? .localized("Not reachable"),
			loopback: loopback ?? .localized("Not reachable")
		)
	}
	
	/// Log label for the route an install is using.
	private func _routeLabel(_ route: DeviceRoute) -> String {
		switch route {
		case .direct:
			let info = _heartbeat.directRouteInfo()
			let iface = info?.interface ?? "unknown"
			let addr = info?.address ?? "unknown"
			let active = info?.heartbeatActive ?? _heartbeat.isDirectHeartbeatActive
			return "direct interface=\(iface) address=\(addr) heartbeat=\(active ? "active" : "inactive")"
		case .loopback:
			return _heartbeat.isRsd ? "rsd" : "vpn"
		}
	}
	
	/// Opens AFC over `route`. Returns a localized failure reason, or nil on success.
	private func _openAFC(route: DeviceRoute, afcClient: inout AfcClientHandle?) -> String? {
		let heartbeat = _heartbeat
		switch route {
		case .direct:
			guard let provider = heartbeat.ensureDirectProvider() else {
				return heartbeat.directProviderFailureReason
			}
			if let error = afc_client_connect(provider, &afcClient) {
				let detail = Self._describeFfiError(error)
				idevice_error_free(error)
				return .localized("Connection failed (%@)", arguments: detail)
			}
			return nil
		case .loopback:
			if heartbeat.isRsd {
				return _connectRSD { afc_client_connect_rsd($0, $1, &afcClient) }
			}
			let loopback = _loopbackProvider()
			guard let provider = loopback.provider else {
				return .localized("Connection failed (%@)", arguments: loopback.detail ?? "Cannot find TCP provider")
			}
			if let error = afc_client_connect(provider, &afcClient) {
				let detail = Self._describeFfiError(error)
				idevice_error_free(error)
				return .localized("Connection failed (%@)", arguments: detail)
			}
			return nil
		}
	}
	
	/// Opens installation_proxy over `route`. Returns a localized failure
	/// reason, or nil on success.
	private func _openInstallationProxy(route: DeviceRoute, into client: inout InstallationProxyClientHandle?) -> String? {
		let heartbeat = _heartbeat
		switch route {
		case .direct:
			guard let provider = heartbeat.ensureDirectProvider() else {
				return heartbeat.directProviderFailureReason
			}
			if let error = installation_proxy_connect(provider, &client) {
				let detail = Self._describeFfiError(error)
				idevice_error_free(error)
				return .localized("Connection failed (%@)", arguments: detail)
			}
			return nil
		case .loopback:
			if heartbeat.isRsd {
				return _connectRSD { installation_proxy_connect_rsd($0, $1, &client) }
			}
			let loopback = _loopbackProvider()
			guard let provider = loopback.provider else {
				return .localized("Connection failed (%@)", arguments: loopback.detail ?? "Cannot find TCP provider")
			}
			if let error = installation_proxy_connect(provider, &client) {
				let detail = Self._describeFfiError(error)
				idevice_error_free(error)
				return .localized("Connection failed (%@)", arguments: detail)
			}
			return nil
		}
	}
	
	/// Connects one service over the shared RSD tunnel. The loopback route was
	/// chosen explicitly, so direct lockdown is not tried again here.
	private func _connectRSD(_ connect: (HeartbeatManager.AdapterHandle, HeartbeatManager.RsdHandshakeHandle) -> UnsafeMutablePointer<IdeviceFfiError>?) -> String? {
		do {
			try _heartbeat.connectRSD(tryDirect: false, connect)
			return nil
		} catch let error as HeartbeatManager.RSDTunnelError {
			return error.detail
		} catch {
			return .localized("Connection failed (%@)", arguments: Self._describeError(error))
		}
	}
	
	/// The Classic loopback TCP provider used before iOS 17.4 (RSD). Starts
	/// the heartbeat if it isn't running and waits briefly for the provider.
	private func _loopbackProvider() -> (provider: HeartbeatManager.TcpProviderHandle?, detail: String?) {
		let heartbeat = _heartbeat
		if let provider = heartbeat.provider { return (provider, nil) }
		heartbeat.start(true)
		let deadline = Date().addingTimeInterval(2)
		while heartbeat.provider == nil, Date() < deadline {
			Thread.sleep(forTimeInterval: 0.1)
		}
		if let provider = heartbeat.provider { return (provider, nil) }
		return (nil, heartbeat.classicProviderFailure)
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
