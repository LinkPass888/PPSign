//
//  ShareViewController.swift
//  PPSignShareExtension
//
//  Receives files shared from other apps and stages them in the shared App
//  Group container, then hands their relative paths to PPSign via
//  ppsign://shared-import. Built only on public Apple APIs: NSItemProvider's
//  loadFileRepresentation streams the provider's file to disk (never Data in
//  memory), and FileManager.copyItem streams the copy into the App Group.
//
//  UI stays invisible for the common case: a clear screen that jumps straight
//  back to PPSign. Only a slow copy (> ~0.4s) shows a small centered spinner,
//  and only a real failure presents an alert.
//

import UIKit
import Foundation
import UniformTypeIdentifiers
import ObjectiveC
import Darwin

final class CopyResultBox: @unchecked Sendable {
	var url: URL?
}

final class ShareViewController: UIViewController {
	private static let appGroupIdentifier = "group.com.linkpass.ppsign"
	private static let sharedImportFolder = "SharedImport"

	private let _spinner = UIActivityIndicatorView(style: .medium)
	private let _spinnerDelay: TimeInterval = 0.4

	private let _copyQueue = DispatchQueue(label: "com.linkpass.ppsign.shareextension.copy", qos: .userInitiated)
	private let _stateLock = NSLock()
	private var _lastError: String?
	private var _batchDirectories: [URL] = []
	private var _finished = false

	private func _t(_ zh: String, _ en: String) -> String {
		Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true ? zh : en
	}

	// MARK: - Lifecycle

	override func viewDidLoad() {
		super.viewDidLoad()
		view.backgroundColor = .clear
		view.isOpaque = false

		_spinner.hidesWhenStopped = true
		_spinner.translatesAutoresizingMaskIntoConstraints = false
		view.addSubview(_spinner)
		NSLayoutConstraint.activate([
			_spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
			_spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
		])

		// Large files take longer than a tap; show a tiny spinner if still copying.
		DispatchQueue.main.asyncAfter(deadline: .now() + _spinnerDelay) { [weak self] in
			guard let self, !self._finished else { return }
			self._spinner.startAnimating()
		}

		_startImport()
	}

	// MARK: - Import

	private func _startImport() {
		let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
			.flatMap { $0.attachments ?? [] }
		guard !providers.isEmpty else {
			_showError(_t("没有找到要导入的文件。", "No file was provided to import."))
			return
		}

		guard let container = FileManager.default.containerURL(
			forSecurityApplicationGroupIdentifier: Self.appGroupIdentifier
		) else {
			_showError(_t(
				"无法访问共享目录，请确认 PPSign 已启用 App Group (group.com.linkpass.ppsign)。",
				"Cannot access the shared container. Make sure PPSign is signed with the App Group group.com.linkpass.ppsign."
			))
			return
		}

		let importRoot = container.appendingPathComponent(Self.sharedImportFolder, isDirectory: true)
		do {
			try FileManager.default.createDirectory(at: importRoot, withIntermediateDirectories: true)
		} catch {
			_showError(_t("无法创建临时目录：%@", "Could not create a temporary folder: %@")
				.replacingOccurrences(of: "%@", with: error.localizedDescription))
			return
		}

		_copyQueue.async { [weak self] in
			self?._copyProviders(providers, into: importRoot)
		}
	}

	private func _copyProviders(_ providers: [NSItemProvider], into root: URL) {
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
		components.queryItems = copied.map { destination in
			let batchName = destination.deletingLastPathComponent().lastPathComponent
			return URLQueryItem(name: "file", value: "\(batchName)/\(destination.lastPathComponent)")
		}
		guard let url = components.url else {
			_showError(_t("无法生成导入链接。", "Could not build the import link."))
			return
		}

		DispatchQueue.main.async { [weak self] in
			guard let self else { return }
			self._finished = true
			self._spinner.stopAnimating()
			self._openMainApp(url)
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
	private func _showError(_ message: String, attempt: Int = 0) {
		DispatchQueue.main.async { [weak self] in
			guard let self else { return }
			self._finished = true
			self._spinner.stopAnimating()
			self._cleanupBatches()
			// Wait for the extension's view to be in a window before presenting.
			guard self.isViewLoaded, (self.view.window != nil || attempt >= 10) else {
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
					self?._showError(message, attempt: attempt + 1)
				}
				return
			}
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

	private func _cleanupBatches() {
		_stateLock.lock()
		let directories = _batchDirectories
		_batchDirectories = []
		_stateLock.unlock()
		for directory in directories {
			try? FileManager.default.removeItem(at: directory)
		}
	}

	// MARK: - Opening the main app

	/// Share extensions cannot call `UIApplication.shared`, so walk up the
	/// responder chain to the host UIApplication and call the modern
	/// `openURL:options:completionHandler:` (with `openURL:` as an old-OS fallback).
	private func _openMainApp(_ url: URL) {
		let modern = NSSelectorFromString("openURL:options:completionHandler:")
		let legacy = NSSelectorFromString("openURL:")

		var responder: UIResponder? = self
		while let current = responder {
			if current.responds(to: modern), let method = class_getInstanceMethod(type(of: current), modern) {
				typealias OpenURL = @convention(c) (AnyObject, Selector, URL, NSDictionary, AnyObject?) -> Void
				let function = unsafeBitCast(method_getImplementation(method), to: OpenURL.self)
				function(current, modern, url, NSDictionary(), nil)
				return
			}
			if current.responds(to: legacy) {
				current.perform(legacy, with: url)
				return
			}
			responder = current.next
		}
	}
}
