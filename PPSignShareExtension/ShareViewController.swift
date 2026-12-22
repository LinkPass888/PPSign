//
//  ShareViewController.swift
//  PPSignShareExtension
//
//  Receives files shared from other apps and stages them in the shared App
//  Group container (picked dynamically from the entitlements / provisioning
//  profile), then hands their relative paths to PPSign via
//  ppsign://shared-import. Built only on public Apple APIs: NSItemProvider's
//  loadFileRepresentation streams the provider's file to disk (never Data in
//  memory), and FileManager.copyItem streams the copy into the App Group.
//
//  When no App Group container is available at all, the extension falls back to
//  a loopback-only HTTP server (Network.framework `NWListener` on 127.0.0.1)
//  and hands the main app `http://127.0.0.1:<port>/<token>/<idx>/<name>` URLs.
//
//  UI is a plain loading card (spinner + label) while files stage, then it
//  jumps straight to PPSign; only a real failure presents an alert.
//

import UIKit
import Foundation
import UniformTypeIdentifiers
import ObjectiveC
import Darwin
import Network

final class CopyResultBox: @unchecked Sendable {
	var url: URL?
}

final class ShareViewController: UIViewController {
	private enum OpenRoute: String {
		case appGroup = "AppGroup"
		case loopback = "Loopback"
	}

	private static let sharedImportFolder = "SharedImport"
	private static let loopbackFolder = "SharedLoopback"
	private static let loopbackTimeoutInterval: TimeInterval = 5 * 60

	/// Unreserved characters safe for one URL path segment (file name).
	private static let _pathSegmentAllowed: CharacterSet = {
		var set = CharacterSet.alphanumerics
		set.insert(charactersIn: "-._~")
		return set
	}()

	private let _spinner = UIActivityIndicatorView(style: .medium)

	private let _copyQueue = DispatchQueue(label: "com.linkpass.ppsign.shareextension.copy", qos: .userInitiated)
	private let _stateLock = NSLock()
	private var _lastError: String?
	private var _batchDirectories: [URL] = []
	private var _loopbackRoots: [URL] = []
	private var _finished = false
	private var _openedMainApp = false
	private var _loopbackServer: LoopbackImportServer?
	private var _loopbackTimeout: DispatchWorkItem?

	override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
		super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
		_configureMinimalPresentation()
	}

	required init?(coder: NSCoder) {
		super.init(coder: coder)
		_configureMinimalPresentation()
	}

	deinit {
		_loopbackTimeout?.cancel()
		_loopbackServer?.stop()
		// Only the loopback staging folders are ours to delete here. App Group
		// batches belong to the main app until it finishes importing them.
		_cleanupLoopbackRoots()
	}

	/// The system presents a share extension full-screen on iPhone with its
	/// own background; a clear 1x1 view does not make that go away, it just
	/// reads as a blank white flash. Show a plain loading card instead and
	/// jump to PPSign as soon as the files are staged.
	private func _configureMinimalPresentation() {
		preferredContentSize = CGSize(width: 320, height: 240)
		// iPhone presents a share extension as a sheet; ask for a short
		// detent so it reads as a small import card, not a full-screen page.
		// (preferredContentSize alone only sizes the iPad popover.)
		if let sheet = sheetPresentationController {
			sheet.detents = [.custom { _ in 240 }]
			sheet.prefersGrabberVisible = false
			sheet.preferredCornerRadius = 24
		}
	}

	private func _t(_ zh: String, _ en: String) -> String {
		Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true ? zh : en
	}

	// MARK: - Lifecycle

	override func loadView() {
		let root = UIView()
		root.backgroundColor = .systemBackground
		root.autoresizingMask = [.flexibleWidth, .flexibleHeight]
		view = root
	}

	override func viewDidLoad() {
		super.viewDidLoad()
		_configureMinimalPresentation()
		_applyChrome()

		_spinner.hidesWhenStopped = true
		_spinner.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(_spinner)
		let label = UILabel()
		label.text = _t("正在导入到 PPSign…", "Importing to PPSign…")
		label.font = .preferredFont(forTextStyle: .subheadline)
		label.textColor = .secondaryLabel
		label.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(label)
		NSLayoutConstraint.activate([
			_spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
			_spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -16),
			label.topAnchor.constraint(equalTo: _spinner.bottomAnchor, constant: 12),
			label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
		])
		_spinner.startAnimating()

		_startImport()
	}

	override func viewWillAppear(_ animated: Bool) {
		super.viewWillAppear(animated)
		_configureMinimalPresentation()
		_applyChrome()
	}

	override func viewDidAppear(_ animated: Bool) {
		super.viewDidAppear(animated)
		_applyChrome()
	}

	override func viewWillLayoutSubviews() {
		super.viewWillLayoutSubviews()
		_applyChrome()
	}

	/// Strip every background the system put around the extension controller
	/// so nothing but our spinner (or an error alert) can paint over PPSign.
	private func _applyChrome() {
		view.backgroundColor = .systemBackground
	}

	// MARK: - Import

	private func _startImport() {
		let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
			.flatMap { $0.attachments ?? [] }
		guard !providers.isEmpty else {
			_showError(_t("没有找到要导入的文件。", "No file was provided to import."))
			return
		}

		if let found = AppGroupContainer.find() {
			let groupIdentifier = found.identifier
			let container = found.url
			NSLog("[PPSignShareExtension] AppGroup container found: %@ (%@)", groupIdentifier, container.path)
			let importRoot = container.appendingPathComponent(Self.sharedImportFolder, isDirectory: true)
			do {
				try FileManager.default.createDirectory(at: importRoot, withIntermediateDirectories: true)
			} catch {
				_showError(_t("无法创建临时目录：%@", "Could not create a temporary folder: %@")
					.replacingOccurrences(of: "%@", with: error.localizedDescription))
				return
			}

			_copyQueue.async { [weak self] in
				self?._copyProviders(providers, into: importRoot, groupIdentifier: groupIdentifier)
			}
			return
		}

		NSLog("[PPSignShareExtension] No usable App Group container (candidates: %@); using loopback",
		      AppGroupContainer.candidateIdentifiers().joined(separator: ", "))

		// No usable App Group container: serve the files over loopback instead
		// of failing with an error alert.
		_copyQueue.async { [weak self] in
			self?._startLoopbackImport(providers)
		}
	}

	private func _copyProviders(_ providers: [NSItemProvider], into root: URL, groupIdentifier: String? = nil) {
		var copied: [URL] = []

		for (index, provider) in providers.enumerated() {
			if let destination = _copyItem(from: provider, index: index, into: root) {
				copied.append(destination)
			}
		}

		guard !copied.isEmpty else {
			let reason = _lastErrorFromState()
			_showError(_t("导入失败：%@", "Import failed: %@")
				.replacingOccurrences(of: "%@", with: reason ?? _t("文件无法读取。", "The file could not be read.")))
			return
		}

		var components = URLComponents()
		components.scheme = "ppsign"
		components.host = "shared-import"
		var queryItems = copied.map { destination in
			let batchName = destination.deletingLastPathComponent().lastPathComponent
			return URLQueryItem(name: "file", value: "\(batchName)/\(destination.lastPathComponent)")
		}
		if let groupIdentifier {
			// Tells the main app exactly which container to read from, so both
			// sides always agree on the same App Group.
			queryItems.append(URLQueryItem(name: "group", value: groupIdentifier))
		}
		components.queryItems = queryItems
		guard let url = components.url else {
			_showError(_t("无法生成导入链接。", "Could not build the import link."))
			return
		}

		NSLog("[PPSignShareExtension] Staged %ld file(s) in App Group, opening main app", copied.count)

		DispatchQueue.main.async { [weak self] in
			guard let self else { return }
			self._finished = true
			self._spinner.stopAnimating()
			self._openMainApp(url, route: .appGroup) { [weak self] success in
				guard let self, success else { return }
				NSLog("[PPSignShareExtension] AppGroup import opened in main app; completing request")
				self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
			}
		}
	}

	// MARK: - Loopback fallback (no App Group container)

	/// Stages the shared files in the extension's own temp directory, serves
	/// them from a loopback-only `NWListener`, and opens the main app with
	/// `ppsign://shared-import?url=...&done=...`.
	private func _startLoopbackImport(_ providers: [NSItemProvider]) {
		let root = FileManager.default.temporaryDirectory
			.appendingPathComponent(Self.loopbackFolder, isDirectory: true)
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		do {
			try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
		} catch {
			_showError(_t("无法创建临时目录：%@", "Could not create a temporary folder: %@")
				.replacingOccurrences(of: "%@", with: error.localizedDescription))
			return
		}
		_registerLoopbackRoot(root)

		var items: [LoopbackImportServer.Item] = []
		for (index, provider) in providers.enumerated() {
			if let destination = _copyItem(from: provider, index: index, into: root) {
				items.append(LoopbackImportServer.Item(url: destination, name: destination.lastPathComponent))
			}
		}

		guard !items.isEmpty else {
			let reason = _lastErrorFromState()
			_showError(_t("导入失败：%@", "Import failed: %@")
				.replacingOccurrences(of: "%@", with: reason ?? _t("文件无法读取。", "The file could not be read.")))
			return
		}

		let token = UUID().uuidString
		let server = LoopbackImportServer(token: token, items: items)
		server.onDone = { [weak self] in
			self?._finishLoopback()
		}

		do {
			let port = try server.start()
			_loopbackServer = server

			var components = URLComponents()
			components.scheme = "ppsign"
			components.host = "shared-import"
			var queryItems: [URLQueryItem] = []
			for (index, item) in items.enumerated() {
				let encodedName = item.name.addingPercentEncoding(withAllowedCharacters: Self._pathSegmentAllowed) ?? "file-\(index + 1)"
				queryItems.append(URLQueryItem(
					name: "url",
					value: "http://127.0.0.1:\(port)/\(token)/\(index)/\(encodedName)"
				))
			}
			queryItems.append(URLQueryItem(
				name: "groupfail",
				value: AppGroupContainer.failureDiagnostic()
			))
			queryItems.append(URLQueryItem(
				name: "done",
				value: "http://127.0.0.1:\(port)/\(token)/done"
			))
			components.queryItems = queryItems

			guard let url = components.url else {
				server.stop()
				_loopbackServer = nil
				_finishLoopback()
				return
			}

			NSLog("[PPSignShareExtension] Loopback server ready on port %ld for %ld file(s)", Int(port), items.count)

			DispatchQueue.main.async { [weak self] in
				guard let self else { return }
				self._openedMainApp = true
				self._spinner.stopAnimating()
				self._scheduleLoopbackTimeout()
				self._openMainApp(url, route: .loopback)
				// Keep running (do not call completeRequest yet): the main app
				// streams the files and then calls `/<token>/done`.
			}
		} catch {
			server.stop()
			_cleanupBatches()
			_showError(_t("无法启动本机传输服务：%@", "Could not start the local transfer service: %@")
				.replacingOccurrences(of: "%@", with: error.localizedDescription))
		}
	}

	private func _scheduleLoopbackTimeout() {
		_loopbackTimeout?.cancel()
		let work = DispatchWorkItem { [weak self] in
			self?._finishLoopback()
		}
		_loopbackTimeout = work
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.loopbackTimeoutInterval, execute: work)
	}

	/// Main app finished fetching (or the timeout fired): stop serving, drop the
	/// staged copies and let the extension exit.
	private func _finishLoopback() {
		DispatchQueue.main.async { [weak self] in
			guard let self, !self._finished else { return }
			self._finished = true
			self._spinner.stopAnimating()
			self._loopbackTimeout?.cancel()
			self._loopbackTimeout = nil
			self._loopbackServer?.stop()
			self._loopbackServer = nil
			self._cleanupBatches()
			self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
		}
	}

	/// Each shared file gets its own `<UUID>/` batch folder so the main app can
	/// delete that folder right after importing the file, even when several
	/// files were shared at once.
	private func _copyItem(from provider: NSItemProvider, index: Int, into root: URL) -> URL? {
		let batch = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
		do {
			try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
		} catch {
			_recordError(error.localizedDescription)
			return nil
		}
		_registerBatch(batch)

		for identifier in _typeIdentifiers(for: provider) {
			let semaphore = DispatchSemaphore(value: 0)
			let box = CopyResultBox()
			provider.loadFileRepresentation(forTypeIdentifier: identifier) { [weak self] tempURL, error in
				defer { semaphore.signal() }
				guard let self else { return }
				guard let tempURL else {
					self._recordError(error?.localizedDescription ?? self._t(
						"文件表示不可用。", "The file representation was unavailable."
					))
					return
				}
				do {
					let name = self._fileName(for: tempURL, provider: provider, typeIdentifier: identifier, index: index, in: batch)
					let target = batch.appendingPathComponent(name)
					try self._copyFile(from: tempURL, to: target)
					box.url = target
				} catch {
					self._recordError(error.localizedDescription)
				}
			}

			_ = semaphore.wait(timeout: .now() + 900)
			if let destination = box.url {
				return destination
			}
		}

		try? FileManager.default.removeItem(at: batch)
		return nil
	}

	/// Specific registered types that conform to `public.data` first, then a
	/// plain `public.data` fallback. Never asks for an in-memory representation.
	private func _typeIdentifiers(for provider: NSItemProvider) -> [String] {
		var identifiers: [String] = []
		for identifier in provider.registeredTypeIdentifiers {
			guard let type = UTType(identifier), type.conforms(to: .data) else { continue }
			if identifier != UTType.data.identifier {
				identifiers.append(identifier)
			}
		}
		identifiers.append(UTType.data.identifier)
		return identifiers
	}

	private func _fileName(
		for tempURL: URL,
		provider: NSItemProvider,
		typeIdentifier: String,
		index: Int,
		in batch: URL
	) -> String {
		var name = tempURL.lastPathComponent
		if name.isEmpty {
			name = provider.suggestedName ?? "file-\(index + 1)"
		}
		name = name
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: ":", with: "_")
		let nsName = name as NSString
		if nsName.pathExtension.isEmpty,
		   let ext = UTType(typeIdentifier)?.preferredFilenameExtension,
		   !ext.isEmpty {
			name += "." + ext
		}

		// Never overwrite a same-named file already staged in this batch.
		var candidate = name
		let base = (name as NSString).deletingPathExtension
		let ext = (name as NSString).pathExtension
		var attempt = 2
		while FileManager.default.fileExists(atPath: batch.appendingPathComponent(candidate).path) {
			candidate = ext.isEmpty ? "\(base)-\(attempt)" : "\(base)-\(attempt).\(ext)"
			attempt += 1
		}
		return candidate
	}

	/// APFS clone when the provider's temp file shares our volume, otherwise a
	/// streaming `copyItem` (constant memory for a 1 GB+ file).
	private func _copyFile(from source: URL, to destination: URL) throws {
		if clonefile(source.path, destination.path, 0) != 0 {
			try FileManager.default.copyItem(at: source, to: destination)
		}
	}

	// MARK: - Failure UI

	/// Only real failures show UI: a compact alert with the reason and Close.
	/// The sheet grows from 1x1 just enough to fit the alert.
	private func _showError(_ message: String, attempt: Int = 0) {
		DispatchQueue.main.async { [weak self] in
			guard let self else { return }
			self._finished = true
			self._spinner.stopAnimating()
			self._loopbackTimeout?.cancel()
			self._loopbackTimeout = nil
			self._loopbackServer?.stop()
			self._loopbackServer = nil
			self._cleanupBatches()
			// Wait for the extension's view to be in a window before presenting.
			guard self.isViewLoaded, self.view.window != nil else {
				if attempt >= 10 {
					// Host app already covers the sheet; the alert would
					// never be reachable, so just end the session.
					self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
					return
				}
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
					self?._showError(message, attempt: attempt + 1)
				}
				return
			}
			self.preferredContentSize = CGSize(width: 300, height: 220)
			self._applyChrome()
			let alert = UIAlertController(title: "PPSign", message: message, preferredStyle: .alert)
			alert.addAction(UIAlertAction(title: self._t("关闭", "Close"), style: .cancel) { [weak self] _ in
				self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
			})
			self.present(alert, animated: true)
		}
	}

	// MARK: - State

	private func _recordError(_ message: String) {
		_stateLock.lock()
		_lastError = message
		_stateLock.unlock()
	}

	private func _lastErrorFromState() -> String? {
		_stateLock.lock()
		defer { _stateLock.unlock() }
		return _lastError
	}

	private func _registerBatch(_ directory: URL) {
		_stateLock.lock()
		_batchDirectories.append(directory)
		_stateLock.unlock()
	}

	private func _registerLoopbackRoot(_ directory: URL) {
		_stateLock.lock()
		_loopbackRoots.append(directory)
		_stateLock.unlock()
	}

	private func _cleanupLoopbackRoots() {
		_stateLock.lock()
		let loopbackRoots = _loopbackRoots
		_loopbackRoots = []
		_stateLock.unlock()
		for root in loopbackRoots {
			try? FileManager.default.removeItem(at: root)
		}
	}

	private func _cleanupBatches() {
		_stateLock.lock()
		let directories = _batchDirectories
		let loopbackRoots = _loopbackRoots
		_batchDirectories = []
		_loopbackRoots = []
		_stateLock.unlock()
		for directory in directories {
			try? FileManager.default.removeItem(at: directory)
		}
		for root in loopbackRoots {
			try? FileManager.default.removeItem(at: root)
		}
	}

	// MARK: - Opening the main app

	/// Launches the host app with `url` as its open-URL payload.
	private func _openMainApp(_ url: URL, route: OpenRoute, completion: ((Bool) -> Void)? = nil) {
		NSLog("[PPSignShareExtension] _openMainApp route=%@ url=%@", route.rawValue, url.absoluteString)

		// SpringBoard silently drops UIApplication openURL from a share
		// extension (the completion can even report success while nothing
		// opens — the white sheet just vanishes). LiveContainer's share
		// extension therefore launches the host app through
		// LSApplicationWorkspace with the URL as the FrontBoard payload,
		// which delivers it to the host's onOpenURL. Same route here.
		guard let hostBundleID = Bundle.main.bundleIdentifier.map({
			($0 as NSString).deletingPathExtension
		}), !hostBundleID.isEmpty,
			let workspaceClassName = String(data: Data(base64Encoded: "TFNBcHBsaWNhdGlvbldvcmtzcGFjZQ==")!, encoding: .utf8),
			let workspaceClass = NSClassFromString(workspaceClassName) as? NSObject.Type,
			let workspace = workspaceClass.perform(NSSelectorFromString("defaultWorkspace"))?.takeUnretainedValue() as? NSObject,
			let configClassName = String(data: Data(base64Encoded: "X0xTT3BlbkNvbmZpZ3VyYXRpb24=")!, encoding: .utf8),
			let configClass = NSClassFromString(configClassName) as? NSObject.Type
		else {
			NSLog("[PPSignShareExtension] LSApplicationWorkspace unavailable route=%@; trying extensionContext.open", route.rawValue)
			_fallbackOpenMainApp(url, route: route, completion: completion)
			return
		}

		let config = configClass.init()
		config.setValue(["__PayloadURL": url], forKey: "frontBoardOptions")

		let selector = NSSelectorFromString("openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:")
		guard workspace.responds(to: selector),
		      let method = class_getInstanceMethod(type(of: workspace), selector)
		else {
			_fallbackOpenMainApp(url, route: route, completion: completion)
			return
		}
		typealias OpenFn = @convention(c) (NSObject, Selector, NSString, NSObject, @convention(block) (Bool, NSError?) -> Void) -> Void
		let function = unsafeBitCast(method_getImplementation(method), to: OpenFn.self)

		var settled = false
		let handler: @convention(block) (Bool, NSError?) -> Void = { [weak self] success, error in
			DispatchQueue.main.async {
				guard !settled else { return }
				settled = true
				NSLog("[PPSignShareExtension] LSApplicationWorkspace open route=%@ success=%@ error=%@",
				      route.rawValue, success ? "true" : "false", error?.localizedDescription ?? "-")
				if success {
					completion?(true)
				} else {
					self?._fallbackOpenMainApp(url, route: route, completion: completion)
				}
			}
		}
		function(workspace, selector, hostBundleID as NSString, config, handler)

		// Never leave the sheet hanging if the completion never fires.
		DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
			guard !settled else { return }
			settled = true
			NSLog("[PPSignShareExtension] LSApplicationWorkspace open timed out route=%@", route.rawValue)
			self?._fallbackOpenMainApp(url, route: route, completion: completion)
		}
	}

	/// Second chance when the responder-chain call reported failure: ask the
	/// extension context itself. If that fails too the user gets an alert
	/// instead of a silently vanishing white sheet.
	private func _fallbackOpenMainApp(_ url: URL, route: OpenRoute, completion: ((Bool) -> Void)?) {
		guard let context = extensionContext else {
			_reportOpenFailure(route: route, detail: "extensionContext is nil")
			completion?(false)
			return
		}
		context.open(url) { [weak self] success in
			DispatchQueue.main.async {
				NSLog("[PPSignShareExtension] extensionContext.open route=%@ success=%@", route.rawValue, success ? "true" : "false")
				if success {
					completion?(true)
				} else {
					self?._reportOpenFailure(route: route, detail: "extensionContext.open returned false")
					completion?(false)
				}
			}
		}
	}

	private func _reportOpenFailure(route: OpenRoute, detail: String?) {
		NSLog("[PPSignShareExtension] open failure route=%@ detail=%@", route.rawValue, detail ?? "-")
		var message = _t(
			"打开 PPSign 失败（模式：%@）。请确认已安装 PPSign 并能正常打开。",
			"Could not open PPSign (mode: %@). Make sure PPSign is installed and can be opened."
		).replacingOccurrences(of: "%@", with: route.rawValue)
		if let detail, !detail.isEmpty {
			message += "\n" + detail
		}
		_showError(message)
	}
}
