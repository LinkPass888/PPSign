import Combine
import Foundation
import SwiftUI

/// A setup problem the user can fix in Settings → Installation before an
/// idevice install can run.
enum InstallSetupIssue: Equatable {
	case pairingMissing
	case noRouteAvailable(message: String)

	var message: String {
		switch self {
		case .pairingMissing:
			.localized("No pairing file found. Go to Settings → Installation to import or create one.")
		case .noRouteAvailable(let message):
			message
		}
	}

	/// Settings row to land on in Settings → Installation.
	var settingsAnchor: String {
		switch self {
		case .pairingMissing: .localized("Pairing")
		case .noRouteAvailable: .localized("Loopback")
		}
	}
}

struct InstallSetupError: LocalizedError {
	let issue: InstallSetupIssue
	var errorDescription: String? { issue.message }
}

extension InstallSetupIssue {
	/// Closes the failed install and opens Settings → Installation at the row
	/// that fixes the problem.
	@MainActor
	func openInstallationSettings() {
		TabSelectionObserver.shared.openSettings(.installation, focus: settingsAnchor)
		InstallQueue.shared.clear()
	}
}

@MainActor
final class AppInstaller: ObservableObject {
	enum Outcome {
		case installed
		case cancelled
		case exported(URL?)
	}

	let app: AppInfoPresentable
	let viewModel: InstallerStatusViewModel

	@Published var fallbackPage: URL?
	@Published private(set) var isAwaitingVPN = false
	@Published private(set) var setupIssue: InstallSetupIssue?

	private let _isSharing: Bool
	private var _installationMethod: Int
	private let _serverMethod = UserDefaults.standard.integer(forKey: "Feather.serverMethod")
	private let _useShareSheet = UserDefaults.standard.bool(forKey: "Feather.useShareSheetForArchiving")

	private var _server: ServerInstaller?
	private var _archive: ArchiveHandler?
	private var _packageTask: Task<(package: URL, exported: URL?), Error>?
	private var _progressTask: Task<Void, Never>?
	private var _statusObserver: AnyCancellable?
	private var _completion: ((Result<Outcome, Error>) -> Void)?
	private var _hasFinished = false
	private var _declineObserver: NSObjectProtocol?
	private var _declineCheck: DispatchWorkItem?
	private var _installedBefore: InstalledAppState?
	private var _packageSize = 0
	private var _payloadSentAt: Date?
	private var _progressObserver: AnyCancellable?

	init(app: AppInfoPresentable, isSharing: Bool = false) {
		self.app = app
		self._isSharing = isSharing
		// Apple ID signed apps can only be installed over idevice (loopback);
		// the local server makes iOS reject them with the "delete a copy and
		// try again" error. Certificate signed apps keep the user's choice.
		let method: Int
		if !isSharing, Self._isAppleIDSigned(app) {
			method = 1
		} else {
			method = UserDefaults.standard.integer(forKey: "Feather.installationMethod")
		}
		self._installationMethod = method
		self.viewModel = InstallerStatusViewModel(isIdevice: method == 1)

		if !isSharing, method == 0 {
			_server = try? ServerInstaller(app: app, viewModel: viewModel)
		}
	}

	/// Whether `app` was signed with an Apple ID rather than a certificate.
	///
	/// Apple ID signing stores no `CertificatePair` on the `Signed` record and
	/// records an `.appleID` choice in `SigningIdentityStore`. Certificate
	/// signing keeps the certificate, and an explicit `.certificate` choice
	/// wins for records signed with "Modify" (no certificate stored).
	/// Imported apps are not signed here and keep the global setting.
	private static func _isAppleIDSigned(_ app: AppInfoPresentable) -> Bool {
		guard let signed = app as? Signed else { return false }
		for bundleID in [app.originalIdentifier, app.identifier].compactMap({ $0 }) {
			if let choice = SigningIdentityStore.choice(for: bundleID) {
				return choice.isAppleID
			}
		}
		return signed.certificate == nil
	}

	deinit {
		_archive?.cleanup()
		_progressTask?.cancel()
		_declineCheck?.cancel()
		if let _declineObserver { NotificationCenter.default.removeObserver(_declineObserver) }
	}

	var isAwaitingPrompt: Bool {
		if case .ready = viewModel.status { true } else { false }
	}

	func start(remaining: Int = 1, completion: @escaping (Result<Outcome, Error>) -> Void) {
		guard _completion == nil, !_hasFinished else { return }
		_completion = completion
		setupIssue = nil

		guard _isSharing || app.identifier != Bundle.main.bundleIdentifier! || _installationMethod == 1 else {
			_finish(.failure(Self.error(.localized("You cannot update '%@' with itself, please switch the installation method to idevice or use an alternative tool.", arguments: Bundle.main.name))))
			return
		}

		_statusObserver = viewModel.$status
			.receive(on: DispatchQueue.main)
			.sink { [weak self] in self?._handle($0) }

		if !_isSharing {
			JobActivity.shared.begin(.installing, app.name ?? .localized("Unknown"), remaining: remaining)
			_progressObserver = viewModel.objectWillChange
				.throttle(for: 1, scheduler: RunLoop.main, latest: true)
				.sink { [viewModel] in JobActivity.shared.updateInstall(viewModel.overallProgress) }
		}

		Task { await _run() }
	}

	func stop() {
		_hasFinished = true
		_completion = nil
		_disarmDeclineWatch()
		_statusObserver = nil
		_progressObserver = nil
		_progressTask?.cancel()
		_progressTask = nil
		_release()
	}

	private func _release() {
		_packageTask?.cancel()
		_packageTask = nil
		_server = nil
		_archive?.cleanup()
		_archive = nil
	}

	// MARK: Pipeline

	private func _run() async {
		let keepAlive = BackgroundTaskManager(
			taskName: "Install",
			expirationTitle: .localized("Installation continuing"),
			expirationBody: .localized("The installation will continue when you reopen the app")
		)
		keepAlive.start()
		defer { keepAlive.stop() }

		do {
			// Fail fast on a missing pairing file instead of packaging first; a
			// mobile-data install may still fall back to Server, which needs none.
			if !_isSharing, _installationMethod == 1,
			   !(await LoopbackVPN.isBlockedOnMobileData()) {
				try _requirePairingFile()
			}
			let (packageUrl, exported) = try await _package()

			guard !_isSharing else {
				_finish(.success(.exported(_useShareSheet ? exported : nil)))
				return
			}

			switch _installationMethod {
			case 1:
				if let selection = try await _connect() {
					try await InstallationProxy(viewModel: viewModel)
						.install(at: packageUrl, suspend: app.identifier == Bundle.main.bundleIdentifier!, selection: selection)
				} else {
					try _switchToServer()
					await _serveForOTA(packageUrl)
				}
			default:
				await _serveForOTA(packageUrl)
			}
		} catch {
			_progressTask?.cancel()
			if let setup = error as? InstallSetupError { setupIssue = setup.issue }
			_finish(.failure(error))
		}
	}

	/// - Returns: The route selection for the install, or nil when mobile data blocks IDevice installs
	private func _connect() async throws -> RouteSelection? {
		if await LoopbackVPN.isBlockedOnMobileData() { return nil }
		try _requirePairingFile()
		return try await _selectRoute()
	}

	private func _requirePairingFile() throws {
		guard HeartbeatManager.hasAnyPairingFile() else {
			throw InstallSetupError(issue: .pairingMissing)
		}
	}

	private func _switchToServer() throws {
		guard LoopbackVPN.usesServerOnMobileData, app.identifier != Bundle.main.bundleIdentifier else {
			throw Self.error(LoopbackVPN.mobileDataMessage)
		}
		FileLogger.log("blocked on mobile data, using the server method", category: "install")
		Toast.info(.localized("IDevice installs need Wi-Fi, using Server instead"), systemImage: "antenna.radiowaves.left.and.right")
		_installationMethod = 0
		viewModel.isIDevice = false
		_server = try ServerInstaller(app: app, viewModel: viewModel)
	}

	/// Picks the route to install over via the shared resolver, keeping the
	/// "Connecting to LocalDevVPN" UI state while the VPN is opening and
	/// mapping failure to this screen's setup error.
	private func _selectRoute() async throws -> RouteSelection {
		let selection = await HeartbeatManager.shared.resolveInstallRoute { [weak self] awaiting in
			self?.isAwaitingVPN = awaiting
		}
		FileLogger.log("install: selectRoute \(selection.logText)", category: "install")
		if selection.hasAvailableRoute { return selection }

		let directReason = selection.reason(for: .direct)
		let loopbackReason = selection.reason(for: .loopback)
		FileLogger.error(
			"install: route checks failed direct=\(directReason) loopback=\(loopbackReason)",
			category: "install"
		)
		throw InstallSetupError(issue: .noRouteAvailable(message: HeartbeatManager.routeFailureMessage(
			direct: directReason,
			loopback: loopbackReason
		)))
	}

	private func _package() async throws -> (package: URL, exported: URL?) {
		let packageStart = ProcessInfo.processInfo.systemUptime
		let handler = ArchiveHandler(app: app, viewModel: viewModel)
		_archive = handler
		let isSharing = _isSharing
		let useShareSheet = _useShareSheet

		let task = Task.detached(priority: .userInitiated) {
			try await handler.move()
			try Task.checkCancellation()
			let package = try await handler.archive(forExport: isSharing)
			try Task.checkCancellation()

			guard isSharing else { return (package: package, exported: URL?.none) }
			return (package: package, exported: try await handler.moveToArchive(package, shouldOpen: !useShareSheet))
		}
		_packageTask = task
		let result = try await task.value
		let elapsed = Int(((ProcessInfo.processInfo.systemUptime - packageStart) * 1000).rounded())
		FileLogger.log("install: package completed \(elapsed)ms", category: "install")
		return result
	}

	private func _serveForOTA(_ packageUrl: URL) async {
		guard let server = _server else {
			_finish(.failure(Self.error(.localized("Could not build the installation link, check your connection and try again."))))
			return
		}

		server.packageUrl = packageUrl
		_packageSize = (try? packageUrl.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

		if _serverMethod == 1 {
			viewModel.status = .sendingManifest
			server.manifestUrl = await ManifestService.resolve(for: app, payload: server.payloadEndpoint)
		}

		var failure = server.startupError
		if failure == nil {
			failure = await server.selfCheck()
		}

		if let id = app.identifier {
			_installedBefore = InstalledAppState.current(for: id)
		}
		FileLogger.log("sending \(app.identifier ?? "?") \(app.version ?? "?"), installed: \(_installedBefore?.description ?? "none")", category: "install")

		viewModel.status = failure.map { .broken($0) } ?? .ready
	}

	// MARK: Status

	private func _handle(_ status: InstallerStatusViewModel.InstallerStatus) {
		switch status {
		case .ready where _installationMethod == 0:
			_armDeclineWatch()
			_openInstall(_serverMethod == 0 ? _server?.iTunesLink : _server?.iTunesLinkExternal)
		case .sendingManifest where _progressTask == nil:
			_armDeclineWatch()
		case .sendingPayload:
			fallbackPage = nil
			_disarmDeclineWatch()
			if _installationMethod == 0 { _startProgressPolling() }
		case .installing where _installationMethod == 0:
			_payloadSentAt = _payloadSentAt ?? Date()
			_startProgressPolling()
		case .completed(let result):
			_progressTask?.cancel()
			_progressTask = nil
			_finish(result.map { .installed })
		case .broken(let error):
			_progressTask?.cancel()
			_progressTask = nil
			_finish(.failure(error))
		default:
			break
		}
	}

	private func _openInstall(_ link: String?) {
		guard let link, let url = URL(string: link) else {
			_finish(.failure(Self.error(.localized("Could not build the installation link, check your connection and try again."))))
			return
		}

		UIApplication.shared.open(url) { [weak self] opened in
			if !opened {
				FileLogger.error("iOS refused the scheme, falling back to the redirect page", category: "install")
				self?.fallbackPage = self?._server?.pageEndpoint
			}
		}
	}

	// Declining iOS's install prompt never reports back.
	private func _armDeclineWatch() {
		guard _declineObserver == nil else { return }

		_declineObserver = NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated { self?._scheduleDeclineCheck(after: 3) }
		}

		_scheduleDeclineCheck(after: 60)
	}

	private func _scheduleDeclineCheck(after delay: TimeInterval) {
		_declineCheck?.cancel()

		let work = DispatchWorkItem { [weak self] in
			guard let self, self.fallbackPage == nil else { return }
			switch self.viewModel.status {
			case .ready, .sendingManifest: Task { await self._cancelIfIdle() }
			default: break
			}
		}

		_declineCheck = work
		DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
	}

	// Slow manifest fetch can mimic a decline.
	private func _cancelIfIdle() async {
		if let id = app.identifier, (UIApplication.installProgress(for: id) ?? 0) > 0 { return }
		switch viewModel.status {
		case .ready, .sendingManifest: _finish(.success(.cancelled))
		default: break
		}
	}

	private func _disarmDeclineWatch() {
		_declineCheck?.cancel()
		_declineCheck = nil

		if let _declineObserver {
			NotificationCenter.default.removeObserver(_declineObserver)
		}
		_declineObserver = nil
	}

	private func _finish(_ result: Result<Outcome, Error>) {
		guard !_hasFinished else { return }
		_hasFinished = true
		_disarmDeclineWatch()
		_statusObserver = nil
		_progressObserver = nil
		fallbackPage = nil

		if case .failure(let error) = result, !viewModel.isFailed {
			viewModel.status = .broken(error)
		}
		if case .success(.installed) = result {
			InstallHistory.shared.record(app, .installed)
			// Apple ID installs keep a small icon thumbnail for the Sideloaded list.
			if Self._isAppleIDSigned(app), let bundleID = app.identifier, !bundleID.isEmpty,
			   let bundleURL = Storage.shared.getAppDirectory(for: app) {
				// Read the icon now: completion?(result) can trigger the
				// delete-after-install cleanup that removes this bundle.
				let icon = FRBundleIconFile.image(in: bundleURL) ?? iconTest(bundleURL)
				if let icon {
					Task.detached(priority: .utility) {
						SideloadedIconCache.save(image: icon, for: bundleID)
					}
				}
			}
			// SideStore/LiveContainer/AltStore pairing + certificate hand-off.
			let installedApp = app
			Task { await SpecialAppHandoff.run(app: installedApp) }
		}

		let completion = _completion
		_completion = nil
		_release()
		completion?(result)
	}

	static let detectsRejectionKey = "PPSign.detectFailedInstalls"

	private static var detectsRejection: Bool {
		UserDefaults.standard.object(forKey: detectsRejectionKey) as? Bool ?? true
	}

	private static func error(_ message: String) -> Error {
		NSError(domain: "Install", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
	}

	// MARK: Progress

	private func _startProgressPolling() {
		guard _progressTask == nil, let bundleID = app.identifier else { return }
		let before = _installedBefore
		// installd can sit on one value for minutes while it unpacks and verifies a big app.
		let stallLimit = 60 + 60 * Double(_packageSize) / 1_000_000_000

		_progressTask = Task.detached(priority: .utility) { [weak self, viewModel] in
			var startedAt: Date?
			var peak = 0.0
			var last = 0.0
			var lastChange = Date()
			var zeroSince: Date?
			var nextStateCheck = Date()

			while !Task.isCancelled {
				let raw = UIApplication.installProgress(for: bundleID) ?? 0.0
				let now = Date()
				let payloadSentAt = await self?._payloadSentAt
				let delivered = await MainActor.run {
					let value = min(1.0, max(viewModel.uploadProgress * 0.6, raw) / 0.9)
					if value > viewModel.installProgress { viewModel.installProgress = value }
					return viewModel.uploadProgress >= 1
				}

				// Until the payload is sent, only a finished install ends the watch.
				if startedAt == nil, raw > 0, payloadSentAt != nil || raw > 0.6 {
					startedAt = now
					lastChange = now
				}
				let hasStarted = startedAt != nil
				peak = max(peak, raw)
				if raw != last {
					last = raw
					lastChange = now
				}
				zeroSince = raw == 0 ? zeroSince ?? now : nil

				var endReason: String?
				if hasStarted, let zeroSince, now.timeIntervalSince(zeroSince) > 2 {
					endReason = "progress ended"
				} else if !hasStarted, delivered, let payloadSentAt, now.timeIntervalSince(payloadSentAt) > 20 {
					endReason = "progress hidden"
				} else if !hasStarted, let payloadSentAt, now.timeIntervalSince(payloadSentAt) > 120 {
					endReason = "never started"
				} else if hasStarted, now.timeIntervalSince(lastChange) > stallLimit {
					endReason = "progress stuck at \(raw) for \(Int(stallLimit))s"
				} else if now >= nextStateCheck {
					// Tiny apps can finish between samples, and iOS doesn't always reset progress afterwards.
					nextStateCheck = now.addingTimeInterval(1)
					if let current = InstalledAppState.current(for: bundleID), current != before {
						endReason = "installed app changed"
					}
				}

				if let endReason {
					await self?._verifyInstall(reason: endReason, started: hasStarted, delivered: delivered, peak: peak, before: before)
					break
				}

				let isLongInstall = startedAt.map { now.timeIntervalSince($0) > 5 } ?? false
				try? await Task.sleep(nanoseconds: isLongInstall ? 250_000_000 : 50_000_000)
			}
		}
	}

	// installd only reaches 0.88 once it accepts the app.
	private func _verifyInstall(reason: String, started: Bool, delivered: Bool, peak: Double, before: InstalledAppState?) {
		let after = app.identifier.flatMap(InstalledAppState.current(for:))
		let replaced = after != nil && after != before
		FileLogger.log("install ended (\(reason)), started=\(started), delivered=\(delivered), peak=\(peak), installed: \(after?.description ?? "none"), replaced=\(replaced)", category: "install")

		if peak < 0.85, !replaced, started || !delivered, Self.detectsRejection {
			FileLogger.error("iOS rejected \(app.identifier ?? "?") \(app.version ?? "?")", category: "install")
			let message: String = started || after != nil
				? .localized("iOS couldn't install the app. If a copy is already installed, delete it and try again.")
				: .localized("iOS never started installing the app. Try again.")
			viewModel.status = .broken(Self.error(message))
			return
		}

		viewModel.installProgress = 1.0
		viewModel.status = .completed(.success(()))
	}
}
