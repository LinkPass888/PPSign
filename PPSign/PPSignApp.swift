//
//  PPSignApp.swift / AppDelegate
//  PPSign
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import Nuke
import BackgroundTasks
import OSLog

@main
struct PPSignApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    let heartbeat = HeartbeatManager.shared

    @StateObject var downloadManager = DownloadManager.shared
    @StateObject private var tabSelection = TabSelectionObserver.shared
    @StateObject private var selfUpdate = SelfUpdateManager.shared
    let storage = Storage.shared

    private var activeManualDownloads: [Download] {
        downloadManager.manualDownloads.filter { 
            $0.isActive || $0.progress > 0 || $0.unpackageProgress > 0 
        }
    }
    
    private var activeNonManualDownloads: [Download] {
        downloadManager.nonManualDownloads.filter { 
            $0.isActive || $0.progress > 0 || $0.unpackageProgress > 0 
        }
    }
    
    private var hasActiveDownloads: Bool {
        !activeManualDownloads.isEmpty || !activeNonManualDownloads.isEmpty
    }
    
    init() {
        Self._migrateLegacyDefaults()
        UserDefaults.standard.register(defaults: [
            "Feather.serverMethod": 0, // Fully Local signing
            "Feather.backgroundDownloadHeaderStartState": "collapsed",
            "Feather.showDownloadHeaderInSourcesTab": true,
            "Feather.downloadDisplayMode": "floating", // Default to floating icon
			"Feather.sourcesShowUpdatesAsTab": true,
            "Feather.downloadOverlayTheme": "darkGrey",
            "Feather.dynamicOverlaySize": true,
            DownloadManager.keepRecentKey: true
        ])
        Trash.purge()

        // Enable liquid glass on iOS 19+
        if #available(iOS 19.0, *) {
            UserDefaults.standard.set(true, forKey: "com.apple.SwiftUI.IgnoreSolariumLinkedOnCheck")
        }

        // Hosted UIKit lists skip scroll edge tracking.
        if #unavailable(iOS 26) {
            let appearance = UITabBarAppearance()
            appearance.configureWithDefaultBackground()
            UITabBar.appearance().scrollEdgeAppearance = appearance
        }
    }
    
    /// Copies pre-rename `RyukSign.*` defaults to `PPSign.*` once, so settings
    /// and toggles keep their values after the rename.
    private static func _migrateLegacyDefaults() {
        let defaults = UserDefaults.standard
        let legacyPrefix = "RyukSign."
        let newPrefix = "PPSign."
        let migrationKey = "_PPSign.didMigrateLegacyDefaults"
        guard !defaults.bool(forKey: migrationKey) else { return }
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(legacyPrefix) {
            let newKey = newPrefix + String(key.dropFirst(legacyPrefix.count))
            if defaults.object(forKey: newKey) == nil {
                defaults.set(value, forKey: newKey)
            }
        }
        defaults.set(true, forKey: migrationKey)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                let downloadDisplayMode = UserDefaults.standard.string(forKey: "Feather.downloadDisplayMode") ?? "floating"

                if downloadDisplayMode == "header" {
                    VStack(spacing: 0) {
                        // Single animation point for header presence
                        if !activeManualDownloads.isEmpty || !activeNonManualDownloads.isEmpty {
                            downloadHeaderContent
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .zIndex(1)
                        }

                        if !downloadManager.failedDownloads.isEmpty {
                            FailedDownloadsHeaderView(downloadManager: downloadManager)
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .zIndex(1)
                        }

                        VariedTabbarView()
                            .environment(\.managedObjectContext, storage.context)
                            .environmentObject(tabSelection)
                            .zIndex(0)
                    }
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: hasActiveDownloads)
                    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: downloadManager.failedDownloads.isEmpty)
                } else {
                    ZStack {
                        VariedTabbarView()
                            .environment(\.managedObjectContext, storage.context)
                            .environmentObject(tabSelection)
                            .zIndex(0)

                        // Floating download bubble and overlay (always present to handle its own animations)
                        DownloadBubbleOverlayContainer(downloadManager: downloadManager)
                            .zIndex(1)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                InstallQueuePill()
            }
            .onOpenURL(perform: _handleURL)
            .onReceive(NotificationCenter.default.publisher(for: .heartbeatInvalidHost)) { _ in
                DispatchQueue.main.async {
                    UIAlertController.showAlertWithOk(
                        title: "InvalidHostID",
                        message: .localized("Your pairing file is invalid and is incompatible with your device, please import a valid pairing file.")
                    )
                }
            }
            .onAppear {
                SignInPromptPresenter.shared.start()
				SystemNotificationCategory.registerAll()

                if let style = UIUserInterfaceStyle(rawValue: UserDefaults.standard.integer(forKey: "Feather.userInterfaceStyle")) {
                    UIApplication.topViewController()?.view.window?.overrideUserInterfaceStyle = style
                }

                UIApplication.topViewController()?.view.window?.tintColor = UIColor(Color.userTintProminent)
                ToastWindowManager.shared.ensure()

                if storage.loadError == nil {
                    CertificateReminders.reschedule()
                }

                if let error = storage.loadError {
                    DispatchQueue.main.async {
                        UIAlertController.showAlertWithOk(
                            title: .localized("Library Unavailable"),
                            message: .localized("Your apps and certificates are safe, but the library couldn't be opened. Free up storage and restart PPSign.\n\n%@", arguments: error.localizedDescription)
                        )
                    }
                }
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active, UserDefaults.standard.object(forKey: AppUpdateChecker.launchCheckKey) as? Bool ?? true {
                    Task { await SourcesViewModel.shared.refreshStale(Storage.shared.getSources()) }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                DuoDisplay.refreshSupportedOrientations()
            }
            .task {
                await selfUpdate.checkOnLaunch()
            }
            .sheet(isPresented: $selfUpdate.presentUpdatePrompt) {
                if let release = selfUpdate.available {
                    SelfUpdateSheet(release: release)
                }
            }
        }
    }

    @ViewBuilder
    private var downloadHeaderContent: some View {
        if !activeManualDownloads.isEmpty {
            DownloadHeaderView(downloadManager: downloadManager)
        } else if !activeNonManualDownloads.isEmpty {
            let showInSourcesTab = UserDefaults.standard.bool(forKey: "Feather.showDownloadHeaderInSourcesTab")
            let shouldHide = tabSelection.selectedTab == .sources && !showInSourcesTab

            if !shouldHide {
                ConditionalDownloadHeaderView(downloads: activeNonManualDownloads)
            }
        }
    }
	
	private func _handleURL(_ url: URL) {
		// ppsign://certificate?data=<base64 p12>&password=… — SideStore
		// answering our request for its certificate.
		if url.scheme == "ppsign", url.host == "certificate" {
			let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
			let query = components?.queryItems?.reduce(into: [String: String]()) {
				$0[$1.name.lowercased()] = $1.value
			} ?? [:]
			guard let encoded = query["data"]?.removingPercentEncoding,
			      let data = Data(base64Encoded: encoded)
			else { return }
			let password = query["password"] ?? ""
			Task {
				do {
					try await RustEngine.shared.importCertificate(data: data, password: password)
					Toast.success(.localized("Certificate imported"))
				} catch {
					UIAlertController.showAlertWithOk(
						title: .localized("Import Failed"),
						message: error.localizedDescription
					)
				}
			}
			return
		}
		// ppsign://shared-import?file=<batch>/<name>&file=... — files staged by the
		// Share Extension in the shared App Group container.
		if url.scheme == "ppsign", url.host == "shared-import" {
			_handleSharedImport(url)
			return
		}
		if url.scheme == "feather" {
			/// feather://import-certificate?p12=<base64>&mobileprovision=<base64>&password=<base64>
			if url.host == "import-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
					let queryItems = components.queryItems
				else {
					return
				}
				
				func queryValue(_ name: String) -> String? {
					queryItems.first(where: { $0.name == name })?.value?.removingPercentEncoding
				}
				
				guard
					let p12Base64 = queryValue("p12"),
					let provisionBase64 = queryValue("mobileprovision"),
					let passwordBase64 = queryValue("password"),
					let passwordData = Data(base64Encoded: passwordBase64),
					let password = String(data: passwordData, encoding: .utf8)
				else {
					return
				}
				
				let generator = UINotificationFeedbackGenerator()
				generator.prepare()
				
				guard
					let p12URL = FileManager.default.decodeAndWrite(base64: p12Base64, pathComponent: ".p12"),
					let provisionURL = FileManager.default.decodeAndWrite(base64: provisionBase64, pathComponent: ".mobileprovision"),
					FR.checkPasswordForCertificate(for: p12URL, with: password, using: provisionURL)
				else {
					generator.notificationOccurred(.error)
					UIAlertController.showAlertWithOk(
						title: .localized("Import Failed"),
						message: .localized("Failed to import certificate. Please check that the certificate and password are valid.")
					)
					return
				}
				
				FR.handleCertificateFiles(
					p12URL: p12URL,
					provisionURL: provisionURL,
					p12Password: password
				) { error in
					if let error = error {
						UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
					} else {
						generator.notificationOccurred(.success)
					}
				}
				
				return
			}
			/// feather://export-certificate?callback_template=<template>
			/// ?callback_template=: This is how we callback to the application requesting the certificate, this will be a url scheme
			/// 	example: livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29
			/// 	decoded: livecontainer://certificate?cert=$(BASE64_CERT)&password=$(PASSWORD)
			/// $(BASE64_CERT) and $(PASSWORD) must be presenting in the callback template so we can replace them with the proper content
			if url.host == "export-certificate" {
				guard
					let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
				else {
					return
				}
				
				let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
				guard let callbackTemplate = queryItems["callback_template"]?.removingPercentEncoding else { return }
				
				FR.exportCertificateAndOpenUrl(using: callbackTemplate)
			}
			/// feather://source/<url>
			if let fullPath = url.validatedScheme(after: "/source/") {
				FR.handleSource(fullPath) { _ in }
			}
			/// feather://install/<url.ipa>
			if
				let fullPath = url.validatedScheme(after: "/install/"),
				let downloadURL = URL(string: fullPath)
			{
				UIAlertController.showAlertWithCancel(
					title: .localized("Install"),
					message: .localized("Do you want to download and install this file?") + "\n\n\(downloadURL)",
					actions: [
						UIAlertAction(title: .localized("Install"), style: .default) { _ in
							_ = DownloadManager.shared.startDownload(from: downloadURL)
						}
					]
				)
			}
		} else {
			let ext = url.pathExtension.lowercased()
			if ext == "ipa" || ext == "tipa" {
				_importSharedIPA(url)
				return
			}

			// Tweak files shared into the app (Open in / share sheet / AirDrop) → Tweak Manager.
			let tweakExtensions: Set<String> = ["dylib", "deb", "framework", "bundle", "zip"]
			if tweakExtensions.contains(ext) {
				_importSharedTweak(url)
				return
			}

			FileLogger.log("Ignoring shared file with unsupported extension: \(url.lastPathComponent)", category: "import")
		}
	}

	private static let _sharedImportFolder = "SharedImport"

	/// ppsign://shared-import?file=<batch>/<name>&file=...(&group=<id>) — files
	/// staged by the Share Extension in our App Group container.
	///
	/// ppsign://shared-import?url=<loopback URL>&...&done=<loopback done URL> —
	/// files served by the Share Extension over 127.0.0.1 when no App Group
	/// container is available.
	private func _handleSharedImport(_ url: URL) {
		let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
		let relatives = queryItems.filter { $0.name == "file" }.compactMap { $0.value }.filter { !$0.isEmpty }
		let loopbackValues = queryItems.filter { $0.name == "url" }.compactMap { $0.value }.filter { !$0.isEmpty }
		let doneValue = queryItems.first { $0.name == "done" }?.value
		let preferredGroup = queryItems.first { $0.name == "group" }?.value

		if !loopbackValues.isEmpty {
			_handleLoopbackSharedImport(loopbackValues, doneValue: doneValue, groupFail: queryItems.first { $0.name == "groupfail" }?.value)
		}

		if relatives.isEmpty {
			if loopbackValues.isEmpty {
				FileLogger.log("Shared import URL has no files", category: "import")
				_showImportError(title: .localized("Import Failed"), message: .localized("No file was provided to import."))
			}
			return
		}

		guard let container = AppGroupContainer.containerURL(preferring: preferredGroup) else {
			let candidates = AppGroupContainer.candidateIdentifiers().joined(separator: ", ")
			FileLogger.error("Shared import: App Group container unavailable (candidates: \(candidates))", category: "import")
			_showImportError(
				title: .localized("Import Failed"),
				message: .localized("Could not access the shared folder. Make sure PPSign is signed with the App Group group.com.linkpass.ppsign.")
			)
			return
		}

		let importRoot = container.appendingPathComponent(Self._sharedImportFolder, isDirectory: true)
		let rootPath = importRoot.standardizedFileURL.resolvingSymlinksInPath().path

		for relative in relatives {
			let candidate = importRoot.appendingPathComponent(relative)
			let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
			guard resolved.path.hasPrefix(rootPath + "/") else {
				FileLogger.error("Shared import rejected path outside SharedImport: \(relative)", category: "import")
				continue
			}
			guard FileManager.default.fileExists(atPath: resolved.path) else {
				FileLogger.error("Shared import file missing: \(resolved.path)", category: "import")
				continue
			}

			// The first path component is the Share Extension's per-file batch folder.
			let batchName = relative.split(separator: "/", omittingEmptySubsequences: true).first.map(String.init)
			let batchDirectory = batchName.map { importRoot.appendingPathComponent($0, isDirectory: true) }

			let ext = resolved.pathExtension.lowercased()
			FileLogger.log("Shared import file: \(resolved.path) (ext=\(ext))", category: "import")
			if ext == "ipa" || ext == "tipa" {
				_importSharedIPA(resolved, cleanupDirectory: batchDirectory)
			} else if ["dylib", "deb", "framework", "bundle", "zip"].contains(ext) {
				_importSharedTweak(resolved, cleanupDirectory: batchDirectory)
			} else {
				FileLogger.error("Shared import unsupported type: \(resolved.lastPathComponent)", category: "import")
				if let batchDirectory { try? FileManager.default.removeItem(at: batchDirectory) }
				Toast.error(.localized("Unsupported file type: %@", arguments: resolved.lastPathComponent), duration: .long)
			}
		}
	}

	// MARK: - Loopback shared import (no App Group container)

	/// Downloads files served by the Share Extension over `127.0.0.1` straight to
	/// disk, imports them through the normal shared-import paths, then calls the
	/// `/<token>/done` URL so the extension can exit and clean up.
	private func _handleLoopbackSharedImport(_ urlStrings: [String], doneValue: String?, groupFail: String? = nil) {
		let loopbackURLs = urlStrings.compactMap { Self._validatedLoopbackURL($0) }
		guard !loopbackURLs.isEmpty else {
			FileLogger.error("Loopback shared import: rejected non-loopback URL(s)", category: "import")
			_showImportError(
				title: .localized("Import Failed"),
				message: .localized("Could not access the shared folder. Make sure PPSign is signed with the App Group group.com.linkpass.ppsign.")
			)
			return
		}
		if loopbackURLs.count != urlStrings.count {
			FileLogger.error("Loopback shared import: dropped \(urlStrings.count - loopbackURLs.count) non-loopback URL(s)", category: "import")
		}
		let doneURL = doneValue.flatMap { Self._validatedLoopbackURL($0) }

		if let groupFail {
			FileLogger.log("Loopback route: extension App Group (\(groupFail)); main app App Group (\(AppGroupContainer.failureDiagnostic()))", category: "import")
		}
		Toast.info(.localized("Importing"), systemImage: "square.and.arrow.down")
		let batchRoot = FileManager.default.temporaryDirectory
			.appendingPathComponent("FeatherLoopback", isDirectory: true)
			.appendingPathComponent(UUID().uuidString, isDirectory: true)

		Task { @MainActor in
			let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "StageSharedImportLoopback") { }
			defer {
				if backgroundTask != .invalid {
					UIApplication.shared.endBackgroundTask(backgroundTask)
				}
			}

			for (index, remoteURL) in loopbackURLs.enumerated() {
				let fileName = Self._loopbackFileName(for: remoteURL, index: index)
				let fileDirectory = batchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
				let destinationURL = fileDirectory.appendingPathComponent(fileName)
				FileLogger.log("Loopback shared import: downloading \(remoteURL.absoluteString)", category: "import")
				do {
					try await Self._downloadLoopbackFile(from: remoteURL, to: destinationURL, directory: fileDirectory)
					let ext = destinationURL.pathExtension.lowercased()
					if ext == "ipa" || ext == "tipa" {
						_importSharedIPA(destinationURL, cleanupDirectory: fileDirectory)
					} else if ["dylib", "deb", "framework", "bundle", "zip"].contains(ext) {
						_importSharedTweak(destinationURL, cleanupDirectory: fileDirectory)
					} else {
						FileLogger.error("Shared import unsupported type: \(destinationURL.lastPathComponent)", category: "import")
						try? FileManager.default.removeItem(at: fileDirectory)
						Toast.error(.localized("Unsupported file type: %@", arguments: destinationURL.lastPathComponent), duration: .long)
					}
				} catch {
					FileLogger.error("Loopback shared import failed for \(remoteURL.lastPathComponent): \(error.localizedDescription)", category: "import")
					try? FileManager.default.removeItem(at: fileDirectory)
					_showImportError(
						title: .localized("Import Failed"),
						message: .localized("Could not copy the shared file into the app.\n\nFile: %@\nReason: %@", arguments: fileName, error.localizedDescription)
					)
				}
			}

			if let doneURL {
				await Self._notifyLoopbackDone(doneURL)
			}
			// The per-file folders are removed by the imports when they finish;
			// drop the batch root only when it is already empty.
			if let remaining = try? FileManager.default.contentsOfDirectory(atPath: batchRoot.path), remaining.isEmpty {
				try? FileManager.default.removeItem(at: batchRoot)
			}
		}
	}

	/// Only plain HTTP to loopback is accepted for loopback imports, so a crafted
	/// `ppsign://` URL can never make the app fetch a remote file (SSRF guard).
	private static func _validatedLoopbackURL(_ raw: String) -> URL? {
		guard let url = URL(string: raw),
		      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
		      components.scheme?.lowercased() == "http",
		      let host = components.host?.lowercased(),
		      host == "127.0.0.1" || host == "localhost"
		else { return nil }
		return url
	}

	private static func _loopbackFileName(for url: URL, index: Int) -> String {
		let pathComponent: String
		if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
			let last = components.path.split(separator: "/").last.map(String.init) ?? ""
			pathComponent = last.removingPercentEncoding ?? last
		} else {
			pathComponent = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
		}
		var name = pathComponent
			.replacingOccurrences(of: "/", with: "_")
			.replacingOccurrences(of: ":", with: "_")
		if name.isEmpty || name == "." || name == ".." {
			name = "file-\(index + 1)"
		}
		return name
	}

	/// Streams one loopback file to disk with `URLSession.download`, never into
	/// memory, and refuses redirects so a local URL cannot bounce off-device.
	private static func _downloadLoopbackFile(from remoteURL: URL, to destinationURL: URL, directory: URL) async throws {
		try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
		let (tempURL, response) = try await URLSession.shared.download(
			from: remoteURL,
			delegate: _loopbackNoRedirectDelegate
		)
		defer { try? FileManager.default.removeItem(at: tempURL) }
		if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
			throw NSError(domain: "PPSignLoopbackImport", code: http.statusCode, userInfo: [
				NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"
			])
		}
		try? FileManager.default.removeItem(at: destinationURL)
		try FileManager.default.cloneOrCopyItem(at: tempURL, to: destinationURL)
	}

	private static let _loopbackNoRedirectDelegate = LoopbackNoRedirectDelegate()

	private static func _notifyLoopbackDone(_ url: URL) async {
		var request = URLRequest(url: url)
		request.httpMethod = "GET"
		request.timeoutInterval = 5
		request.cachePolicy = .reloadIgnoringLocalCacheData
		do {
			let (tempURL, response) = try await URLSession.shared.download(
				for: request,
				delegate: _loopbackNoRedirectDelegate
			)
			try? FileManager.default.removeItem(at: tempURL)
			if let http = response as? HTTPURLResponse {
				FileLogger.log("Loopback shared import done (HTTP \(http.statusCode))", category: "import")
			}
		} catch {
			FileLogger.log("Loopback shared import done notification failed: \(error.localizedDescription)", category: "import")
		}
	}

	/// Imports an IPA/TIPA shared into the app ("Open in" / share sheet / AirDrop).
	///
	/// Files already inside our sandbox (`Documents/Inbox`, tmp) go straight to the
	/// archive flow — no security scope and no extra 1 GB copy. Files outside the
	/// sandbox are security-scoped and staged into tmp on a background task, with a
	/// background assertion so a large copy keeps running if the user leaves.
	private func _importSharedIPA(_ url: URL, cleanupDirectory: URL? = nil) {
		let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
		FileLogger.log("Shared file received: \(url.path) (\(size) bytes)", category: "import")
		Toast.info(.localized("Importing"), systemImage: "square.and.arrow.down")
		// Land on Library: the import runs in the background and the app
		// only appears there when it finishes, so show that tab (and its
		// download progress) instead of leaving the user on whatever tab
		// was open with nothing visibly happening.
		TabSelectionObserver.shared.selectedTab = .library

		let sourceURL = url
		if cleanupDirectory != nil || Self._isInsideSandbox(url) {
			FileLogger.log("Shared file is already local; skipping staged copy", category: "import")
			_startArchiveImport(from: url, sourceURL: sourceURL, cleanupDirectory: cleanupDirectory)
			return
		}

		let tempDir = FileManager.default.uniqueTemporaryDirectory("FeatherShared")
		let destinationURL = tempDir.appendingPathComponent(url.lastPathComponent)
		let didStartAccessing = url.startAccessingSecurityScopedResource()
		FileLogger.log("Staging shared file to \(destinationURL.path) (securityScoped=\(didStartAccessing))", category: "import")

		Task { @MainActor in
			let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "StageSharedFile") { }
			let copyResult = await Task.detached(priority: .userInitiated) { () -> (copyError: Error?, coordinatorError: NSError?) in
				defer {
					if didStartAccessing {
						sourceURL.stopAccessingSecurityScopedResource()
					}
				}

				let coordinator = NSFileCoordinator()
				var coordinatorError: NSError?
				var copyError: Error?
				coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordinatorError) { coordinatedURL in
					do {
						try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
						try FileManager.default.cloneOrCopyItem(at: coordinatedURL, to: destinationURL)
					} catch {
						copyError = error
					}
				}
				return (copyError, coordinatorError)
			}.value
			if backgroundTask != .invalid {
				UIApplication.shared.endBackgroundTask(backgroundTask)
			}

			// Surface the real reason the staged copy failed, if any.
			if let error = copyResult.copyError {
				FileLogger.error("Staging copy failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "import")
				self._showImportError(
					title: .localized("Import Failed"),
					message: .localized("Could not copy the shared file into the app.\n\nFile: %@\nReason: %@", arguments: url.lastPathComponent, error.localizedDescription)
				)
				return
			}

			if let error = copyResult.coordinatorError {
				FileLogger.error("File coordination failed for \(url.lastPathComponent): \(error.localizedDescription)", category: "import")
				self._showImportError(
					title: .localized("Import Failed"),
					message: .localized("Could not read the shared file. The other app may have denied access.\n\nFile: %@\nReason: %@", arguments: url.lastPathComponent, error.localizedDescription)
				)
				return
			}

			guard FileManager.default.fileExists(atPath: destinationURL.path) else {
				FileLogger.error("Staged file missing after copy: \(destinationURL.path)", category: "import")
				self._showImportError(
					title: .localized("Import Failed"),
					message: .localized("The shared file could not be copied into the app. It may be inaccessible, or storage may be full.\n\nFile: %@", arguments: url.lastPathComponent)
				)
				return
			}

			FileLogger.log("Staged shared file ready: \(destinationURL.path)", category: "import")
			self._startArchiveImport(from: destinationURL, sourceURL: sourceURL, cleanupDirectory: cleanupDirectory)
		}
	}

	private func _startArchiveImport(from fileURL: URL, sourceURL: URL, cleanupDirectory: URL? = nil) {
		// Manual download to show progress in the header; completion reports the real outcome.
		let id = "FeatherManualDownload_\(UUID().uuidString)"
		FileLogger.log("Starting archive import for \(fileURL.lastPathComponent)", category: "import")
		_ = DownloadManager.shared.startArchive(from: fileURL, id: id) { error in
			if let error = error {
				FileLogger.error("Archive import failed for \(sourceURL.lastPathComponent): \(error.localizedDescription)", category: "import")
				// Keep the Inbox copy so the user can retry; SharedImport batches are
				// cleaned up so a 1 GB+ temp copy does not linger.
				if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
				self._showImportError(title: .localized("Import Failed"), message: error.localizedDescription)
			} else {
				// Imported into the library: drop the Documents/Inbox source and the Share Extension batch.
				FileManager.default.removeInboxFileIfNeeded(at: sourceURL)
				if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
				FileLogger.log("Archive import finished for \(sourceURL.lastPathComponent)", category: "import")
				Toast.success(.localized("Imported successfully"), systemImage: "square.and.arrow.down.fill")
			}
		}
	}

	/// Presents an import error alert even before the window is key (cold launch).
	/// The default presenter on `UIAlertController.showErrorWithCopy` force-unwraps.
	private func _showImportError(title: String, message: String, attempt: Int = 0) {
		DispatchQueue.main.async {
			if let presenter = UIApplication.topViewController() {
				UIAlertController.showErrorWithCopy(presenter, title: title, message: message)
			} else if attempt < 25 {
				DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
					self._showImportError(title: title, message: message, attempt: attempt + 1)
				}
			}
		}
	}

	private static func _isInsideSandbox(_ url: URL) -> Bool {
		guard url.isFileURL else { return false }
		let path = url.standardizedFileURL.resolvingSymlinksInPath().path
		let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
		return path.hasPrefix(home + "/")
	}

	/// Imports a tweak file shared into the app. Archives are unpacked and scanned for
	/// injectables; everything else is added directly. Cleans up its temp copy afterwards.
	private func _importSharedTweak(_ url: URL, cleanupDirectory: URL? = nil) {
		let ext = url.pathExtension.lowercased()
		let tempDir = FileManager.default.temporaryDirectory
			.appendingPathComponent("FeatherSharedTweak_\(UUID().uuidString)", isDirectory: true)
		let destinationURL = tempDir.appendingPathComponent(url.lastPathComponent)

		// Same background copy as app imports: large tweak archives can be
		// shared from another container/FileProvider and would block the UI.
		Toast.info(.localized("Importing"), systemImage: "square.and.arrow.down")
		TabSelectionObserver.shared.selectedTab = .library
		let sourceURL = url
		let didStartAccessing = url.startAccessingSecurityScopedResource()

		Task { @MainActor in
			let copyFailed = await Task.detached(priority: .userInitiated) { () -> Bool in
				defer {
					if didStartAccessing {
						sourceURL.stopAccessingSecurityScopedResource()
					}
				}

				let coordinator = NSFileCoordinator()
				var coordinatorError: NSError?
				var copyError: Error?
				coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordinatorError) { coordinatedURL in
					do {
						try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
						try FileManager.default.cloneOrCopyItem(at: coordinatedURL, to: destinationURL)
					} catch {
						copyError = error
					}
				}
				if copyError != nil || coordinatorError != nil {
					return true
				}
				return !FileManager.default.fileExists(atPath: destinationURL.path)
			}.value

			guard !copyFailed else {
				Toast.error(.localized("Import Failed"), duration: .long)
				return
			}

			if ext == "zip" {
				Task {
					do {
						let result = try await TweakExtractor.extract(fromZip: destinationURL)
						await MainActor.run {
							// Ignore artifacts inside a packaged app (a zipped .app/Payload).
							let injectables = result.candidates.filter { !$0.url.path.contains(".app/") }
							var added = 0
							for candidate in injectables {
								if TweakManager.shared.addTweak(
									name: candidate.url.deletingPathExtension().lastPathComponent,
									from: candidate.url
								) != nil { added += 1 }
							}
							try? FileManager.default.removeItem(at: result.workDir)
							try? FileManager.default.removeItem(at: tempDir)
							if added > 0 {
								FileManager.default.removeInboxFileIfNeeded(at: url)
								if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
								Toast.success(String.localized("Added %lld tweaks", arguments: added), systemImage: "wrench.and.screwdriver.fill")
							} else {
								Toast.error(.localized("No tweaks found in the archive"), duration: .long)
							}
						}
					} catch {
						await MainActor.run {
							try? FileManager.default.removeItem(at: tempDir)
							Toast.error(error.localizedDescription, duration: .long)
						}
					}
				}
			} else {
				if TweakManager.shared.addTweak(
					name: destinationURL.deletingPathExtension().lastPathComponent,
					from: destinationURL
				) != nil {
					FileManager.default.removeInboxFileIfNeeded(at: url)
					if let cleanupDirectory { try? FileManager.default.removeItem(at: cleanupDirectory) }
					Toast.success(.localized("Added to Tweak Manager"), systemImage: "wrench.and.screwdriver.fill")
				} else {
					Toast.error(.localized("Couldn't import tweak"), duration: .sticky)
				}
				try? FileManager.default.removeItem(at: tempDir)
			}
		}
	}
}


class AppDelegate: NSObject, UIApplicationDelegate, DownloadManager.ErrorDelegate {
	func application(
		_ application: UIApplication,
		didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
	) -> Bool {
		_createPipeline()
		_createDocumentsDirectories()
		StorageManager.purgeStaleTemporary()
		StorageManager.purgeStaleInbox()
		StorageManager.purgeStaleSharedImports()
		InstallCleanup.flush()
		_addDefaultCertificates()
		FR.refreshSSLCertificatesIfStale()
		_registerBackgroundTasks()


		DownloadManager.shared.errorDelegate = self

		return true
	}
	
	func application(
		_ application: UIApplication,
		supportedInterfaceOrientationsFor window: UIWindow?
	) -> UIInterfaceOrientationMask {
		DuoDisplay.supportedOrientations(for: window)
	}

	// MARK: - DownloadManager.ErrorDelegate
	
	func showUIErrorMessage(title: String, message: String) {
		DispatchQueue.main.async {
			UIAlertController.showErrorWithCopy(
				title: .localized(title),
				message: message
			)
		}
	}

	func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        DownloadManager.shared.backgroundCompletionHandler = completionHandler
    }
	
	private func _registerBackgroundTasks() {
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 19.0, *) {
            // BGContinuedProcessingTask: user-initiated download that starts foreground, continues backgrounded.
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: "com.linkpass.ppsign.background.download.continued",
                using: nil
            ) { task in
                guard let continuedTask = task as? BGContinuedProcessingTask else { return }
                self._handleContinuedProcessing(task: continuedTask)
            }
        }
        #endif

        // BGProcessingTask: scheduled background downloads (iOS 16+).
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.linkpass.ppsign.background.download",
            using: nil
        ) { task in
            self._handleBackgroundDownload(task: task as! BGProcessingTask)
        }

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: "com.linkpass.ppsign.background.refresh",
            using: nil
        ) { task in
            self._handleBackgroundRefresh(task: task as! BGAppRefreshTask)
        }
    }
	
	#if !targetEnvironment(macCatalyst)
	@available(iOS 19.0, *)
	private func _handleContinuedProcessing(task: BGContinuedProcessingTask) {
        // Runs in background; DownloadManager already handles Live Activity updates.
        var wasExpired = false

        task.expirationHandler = {
            wasExpired = true
            // Don't pause — let DownloadManager handle continuation.
            task.setTaskCompleted(success: false)
        }

        // Progress tracking is required by the system.
        let progress = task.progress
        progress.totalUnitCount = 100

        DispatchQueue.global(qos: .userInitiated).async {
            while !wasExpired && !DownloadManager.shared.downloads.isEmpty {
                let activeDownloads = DownloadManager.shared.downloads.filter {
                    $0.isActive || ($0.progress > 0 && $0.progress < 1.0 && !$0.isPaused)
                }

                if activeDownloads.isEmpty {
                    progress.completedUnitCount = 100
                    break
                }

                let totalProgress = activeDownloads.reduce(0.0) { $0 + $1.progress }
                let averageProgress = activeDownloads.isEmpty ? 1.0 : totalProgress / Double(activeDownloads.count)
                progress.completedUnitCount = Int64(averageProgress * 100)

                Thread.sleep(forTimeInterval: 2.0)
            }

            task.setTaskCompleted(success: !wasExpired && DownloadManager.shared.downloads.isEmpty)
        }
    }
	#endif

	// iOS 17 and below.
	private func _handleBackgroundDownload(task: BGProcessingTask) {
        task.expirationHandler = {
            DownloadManager.shared.pauseAllDownloads()
            task.setTaskCompleted(success: false)
        }

        DownloadManager.shared.resumeAllDownloads()

        let timeout: TimeInterval = 4 * 60
        let startTime = Date()

        DispatchQueue.global().async {
            while !DownloadManager.shared.downloads.isEmpty {
                if Date().timeIntervalSince(startTime) > timeout {
                    break
                }
                Thread.sleep(forTimeInterval: 5.0)
            }
            task.setTaskCompleted(success: true)
        }
    }
	
	private func _handleBackgroundRefresh(task: BGAppRefreshTask) {
        task.expirationHandler = {
            task.setTaskCompleted(success: false)
        }

        // Schedule a processing task if downloads are still pending.
        if !DownloadManager.shared.downloads.isEmpty {
            _scheduleBackgroundDownloadTask()
        }

        task.setTaskCompleted(success: true)
    }

    func _scheduleBackgroundDownloadTask() {
        let request = BGProcessingTaskRequest(identifier: "com.linkpass.ppsign.background.download")
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 1)

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
        }
    }

    // iOS 19+: for active foreground downloads that may be backgrounded.
    @available(iOS 19.0, *)
    func submitContinuedProcessingTask() {
        #if !targetEnvironment(macCatalyst)
        let activeDownloads = DownloadManager.shared.downloads.filter {
            $0.isActive || ($0.progress > 0 && $0.progress < 1.0)
        }

        guard !activeDownloads.isEmpty else { return }

        let count = activeDownloads.count
        let request = BGContinuedProcessingTaskRequest(
            identifier: "com.linkpass.ppsign.background.download.continued",
            title: .localized("Downloading Apps"),
            subtitle: .localized("Processing %lld items", arguments: count)
        )

        // .queue lets the task continue if backgrounded.
        request.strategy = .queue

        if BGTaskScheduler.supportedResources.contains(.gpu) {
            request.requiredResources = .gpu
        }

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Logger.misc.error("Failed to submit BGContinuedProcessingTask: \(error.localizedDescription)")
        }
        #endif
    }

	private func _addDefaultCertificates() {
		CertificateAutoImporter.shared.importBundledCertificatesIfNeeded()
	}
	
	private func _createPipeline() {
		DataLoader.sharedUrlCache.diskCapacity = 0
		
		let pipeline = ImagePipeline {
			let dataLoader: DataLoader = {
				let config = URLSessionConfiguration.default
				config.urlCache = nil
				return DataLoader(configuration: config)
			}()
			let dataCache = try? DataCache(name: "thewonderofyou.Feather.datacache") // disk cache
			let imageCache = Nuke.ImageCache() // memory cache
			dataCache?.sizeLimit = 500 * 1024 * 1024
			imageCache.costLimit = 100 * 1024 * 1024
			$0.dataCache = dataCache
			$0.imageCache = imageCache
			$0.dataLoader = dataLoader
			$0.dataCachePolicy = .automatic
			$0.isStoringPreviewsInMemoryCache = false
		}
		
		ImagePipeline.shared = pipeline
	}
	
	private func _createDocumentsDirectories() {
		let fileManager = FileManager.default

		let directories: [URL] = [
			fileManager.archives,
			fileManager.certificates,
			fileManager.signed,
			fileManager.unsigned
		]
		
		for url in directories {
			try? fileManager.createDirectoryIfNeeded(at: url)
		}
	}
}

/// Refuses HTTP redirects for loopback shared-import requests so a local URL
/// can never bounce the download to a remote host.
private final class LoopbackNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
	func urlSession(
		_ session: URLSession,
		task: URLSessionTask,
		willPerformHTTPRedirection response: HTTPURLResponse,
		newRequest request: URLRequest,
		completionHandler: @escaping (URLRequest?) -> Void
	) {
		completionHandler(nil)
	}
}
