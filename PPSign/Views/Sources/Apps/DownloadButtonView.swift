//
//  DownloadButtonView.swift
//  PPSign
//
//  Created by samsam on 7/25/25.
//
import SwiftUI
import Combine
import AltSourceKit
import NimbleViews
import NimbleExtensions
import CoreData

// MARK: - Tab Selection Observer
class TabSelectionObserver: ObservableObject {
	static let shared = TabSelectionObserver()
	@Published var selectedTab: TabEnum = TabBarPreferences.shared.resolvedLaunchTab
	@Published var highlightedAppUUID: String?
	@Published var sourcesRetapped: Bool = false
	
	private var highlightTimer: Timer?
	
	func navigateToLibraryWithHighlight(uuid: String) {
		highlightedAppUUID = uuid
		DispatchQueue.main.async {
			self.selectedTab = .library
		}
		
		highlightTimer?.invalidate()
		highlightTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
			DispatchQueue.main.async {
				withAnimation(.easeOut(duration: 0.3)) {
					self.highlightedAppUUID = nil
				}
			}
		}
	}
}

struct DownloadButtonView: View {
	let app: ASRepository.App
	let source: ASRepository
	@ObservedObject private var _updateChecker = AppUpdateChecker.shared

	@State private var installedApp: InstalledAppInfo? = nil
	@State private var isCheckingInstalled = true
	@State private var hasAppeared = false
	@State private var activeDownload: Download? = nil

	private let tabSelection = TabSelectionObserver.shared

	struct InstalledAppInfo: Equatable {
		let bundleID: String
		let uuid: String
		let name: String
		let version: String?
		let type: AppType
		let sourceVersion: String?

		enum AppType: Equatable {
			case signed
			case imported
		}

		var isDowngrade: Bool {
			guard let version, let sourceVersion else { return false }
			return AppUpdateChecker.isNewerVersion(version, than: sourceVersion)
		}
	}

	private var _hasUpdate: Bool {
		if _updateChecker.hasUpdate(forUniqueID: app.currentUniqueId) {
			return true
		}
		return app.id.map { _updateChecker.hasUpdate(forBundleID: $0) } ?? false
	}

	/// Signed records changed: re-check whether this row's app is installed.
	private var _signedLibraryChanges: AnyPublisher<Void, Never> {
		NotificationCenter.default.publisher(
			for: .NSManagedObjectContextObjectsDidChange,
			object: Storage.shared.context
		)
		.filter { note in
			[NSInsertedObjectsKey, NSDeletedObjectsKey, NSUpdatedObjectsKey].contains { key in
				(note.userInfo?[key] as? Set<NSManagedObject>)?.contains { $0 is Signed } == true
			}
		}
		.map { _ in () }
		.debounce(for: .milliseconds(200), scheduler: RunLoop.main)
		.eraseToAnyPublisher()
	}

	var body: some View {
		ZStack {
			if let currentDownload = activeDownload {
				DownloadProgressButton(download: currentDownload)
					.transition(.scale.combined(with: .opacity))
			} else if let installedApp = installedApp {
				HStack(spacing: 8) {
					if _hasUpdate {
						UpdateCapsuleButton { _download() }
							.transition(.scale.combined(with: .opacity))
					} else if installedApp.isDowngrade {
						Button {
							NBHaptic.tap()
							_download()
						} label: {
							Text(.localized("Get"))
								.lineLimit(1)
								.font(.headline.bold())
								.foregroundStyle(.secondary)
								.padding(.horizontal, 20)
								.padding(.vertical, 6)
								.background(Color(uiColor: .quaternarySystemFill))
								.clipShape(Capsule())
						}
						.buttonStyle(.borderless)
						.transition(.scale.combined(with: .opacity))
					} else {
						Button {
							tabSelection.navigateToLibraryWithHighlight(uuid: installedApp.uuid)
						} label: {
							Text(.localized(installedApp.type == .imported ? "Imported" : "Installed"))
								.lineLimit(1)
								.font(.headline.bold())
								.foregroundStyle(.secondary)
								.padding(.horizontal, 16)
								.padding(.vertical, 6)
								.background(Color(uiColor: .quaternarySystemFill))
								.clipShape(Capsule())
						}
						.buttonStyle(.borderless)
						.transition(.scale.combined(with: .opacity))
					}
					
					if !_hasUpdate {
						Menu {
							Button {
								tabSelection.navigateToLibraryWithHighlight(uuid: installedApp.uuid)
							} label: {
								Label(.localized("View in Library"), systemImage: "square.grid.2x2")
							}

							Button {
								NBHaptic.tap()
								_download()
							} label: {
								Label(.localized("Download Again"), systemImage: "arrow.down.circle")
							}
						} label: {
							Image(systemName: "ellipsis.circle")
								.accessibilityLabel(String.localized("More"))
								.font(.body.bold())
								.foregroundStyle(Color.accentColor)
								.frame(width: 31, height: 31)
								.background(Color(uiColor: .quaternarySystemFill))
								.clipShape(Circle())
						}
						.buttonStyle(.borderless)
					}
				}
			} else if !isCheckingInstalled {
				if _hasUpdate {
					UpdateCapsuleButton { _download() }
						.transition(.scale.combined(with: .opacity))
				} else {
					Button {
						NBHaptic.tap()
						_download()
					} label: {
						Text(.localized("Get"))
							.lineLimit(1)
							.font(.headline.bold())
							.foregroundStyle(Color.accentColor)
							.padding(.horizontal, 20)
							.padding(.vertical, 6)
							.background(Color(uiColor: .quaternarySystemFill))
							.clipShape(Capsule())
					}
					.buttonStyle(.borderless)
					.transition(.scale.combined(with: .opacity))
				}
			}
		}
		.onReceive(DownloadManager.shared.$downloads) { downloads in
			let current = downloads.first { $0.id == app.currentUniqueId }
			if current?.id != activeDownload?.id {
				activeDownload = current
			}
		}
		.onReceive(_signedLibraryChanges) { _ in
			checkIfInstalled()
		}
		.onReceive(NotificationCenter.default.publisher(for: AppOrigins.didChange)) { _ in
			checkIfInstalled()
		}
		.onChange(of: app.currentUniqueId) { _ in
			let current = DownloadManager.shared.getDownload(by: app.currentUniqueId)
			if current?.id != activeDownload?.id {
				activeDownload = current
			}
			checkIfInstalled()
		}
		.onAppear {
			checkIfInstalled()
			// Delay setting hasAppeared to prevent initial animation
			DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
				hasAppeared = true
			}
		}
		.animation(hasAppeared ? .easeInOut(duration: 0.25) : nil, value: activeDownload != nil)
		.animation(hasAppeared ? .easeInOut(duration: 0.25) : nil, value: installedApp != nil)
	}

	private func _download() {
		DownloadManager.shared.startDownload(for: app, from: SourcesViewModel.shared.sourceID(for: source))
	}

	private func checkIfInstalled() {
		let appBundleId = app.id ?? ""
		var info: InstalledAppInfo? = nil

		// Installed means on the device, by bundle ID as signed here.
		// Local records alone don't count.
		if !appBundleId.isEmpty {
			info = _installedInfo(for: appBundleId)
		}
		// GitHub repository sources synthesize app.id (github.owner.repo),
		// which never matches the real bundle ID on the device. AppOrigins
		// records which source app each library entry came from, so try the
		// real bundle IDs it links to this source app.
		if info == nil, !appBundleId.isEmpty {
			for bundleID in _originBundleIDs(for: appBundleId) where bundleID != appBundleId {
				if let found = _installedInfo(for: bundleID) {
					info = found
					break
				}
			}
		}
		if installedApp != info {
			installedApp = info
		}
		if isCheckingInstalled {
			isCheckingInstalled = false
		}
	}

	/// The installed copy of `bundleID`: the registry probe first, then the
	/// cached device enumeration (same source AppUpdateChecker uses) which
	/// still knows sideloads signed with another team, with its team-suffixed
	/// bundle ID.
	private func _installedInfo(for bundleID: String) -> InstalledAppInfo? {
		if let installed = InstalledAppState.installedSourceApp(bundleID) {
			return InstalledAppInfo(
				bundleID: installed.bundleID,
				uuid: Self._signedUUID(for: installed.bundleID) ?? "",
				name: app.currentName,
				version: installed.state.version,
				type: .signed,
				sourceVersion: app.currentVersion
			)
		}
		let deviceApps = UserDefaults.standard.data(forKey: "PPSign.cachedDeviceApps")
			.flatMap { try? JSONDecoder().decode([RustEngine.SideloadedApp].self, from: $0) } ?? []
		guard let device = deviceApps.first(where: { $0.bundleID == bundleID || $0.bundleID.hasPrefix(bundleID + ".") }) else {
			return nil
		}
		return InstalledAppInfo(
			bundleID: device.bundleID,
			uuid: Self._signedUUID(for: device.bundleID) ?? Self._signedUUID(for: bundleID) ?? "",
			name: app.currentName,
			version: device.version,
			type: .signed,
			sourceVersion: app.currentVersion
		)
	}

	/// Real bundle IDs of library entries recorded in AppOrigins as coming
	/// from this source app (or from this source, matched by name).
	private func _originBundleIDs(for appBundleId: String) -> [String] {
		let origins = AppOrigins.shared.all
		let sourceID = SourcesViewModel.shared.sourceID(for: source)
		let appIDs = Set([appBundleId, app.currentUniqueId])
		var ids: [String] = []
		for libraryApp in Storage.shared.getAllApps() {
			guard
				let uuid = libraryApp.uuid,
				let origin = origins[uuid],
				origin.appID.map({ appIDs.contains($0) }) == true
					|| (sourceID != nil && origin.source == sourceID
						&& (origin.name == app.name || origin.name == app.currentName))
			else { continue }
			guard let id = libraryApp.originalIdentifier ?? libraryApp.identifier, !id.isEmpty else { continue }
			if !ids.contains(id) {
				ids.append(id)
			}
		}
		return ids
	}

	/// Single indexed lookup instead of fetching both library tables for every row.
	private static func _signedUUID(for bundleID: String) -> String? {
		let request: NSFetchRequest<Signed> = Signed.fetchRequest()
		request.predicate = NSPredicate(format: "identifier == %@", bundleID)
		request.fetchLimit = 1
		return (try? Storage.shared.context.fetch(request))?.first?.uuid
	}
}
struct DownloadProgressButton: View {
	let download: Download
	@State private var _phase: DownloadPhase = .queued
	@State private var _progress: Double = 0

	private var _changes: AnyPublisher<Void, Never> {
		Publishers.MergeMany(
			download.$progress.map { _ in }.eraseToAnyPublisher(),
			download.$unpackageProgress.map { _ in }.eraseToAnyPublisher(),
			download.$isPaused.map { _ in }.eraseToAnyPublisher(),
			download.$isImporting.map { _ in }.eraseToAnyPublisher(),
			download.$isSigning.map { _ in }.eraseToAnyPublisher()
		)
		.receive(on: DispatchQueue.main)
		.throttle(for: .seconds(0.1), scheduler: DispatchQueue.main, latest: true)
		.eraseToAnyPublisher()
	}

	private var _symbol: String {
		switch _phase {
		case .importing: "archivebox"
		case .signing: "signature"
		default: "square.fill"
		}
	}

	var body: some View {
		ZStack {
			DownloadPhaseRing(phase: _phase, progress: _progress, size: 31, lineWidth: 2.3)
			Image(systemName: _symbol)
				.foregroundStyle(_phase.tint)
				.font(.footnote.bold())
		}
		.contentShape(Circle())
		.onTapGesture {
			if download.canCancel {
				DownloadManager.shared.cancelDownload(download)
			}
		}
		.onReceive(_changes) {
			_phase = download.phase
			_progress = download.phaseProgress
		}
	}
}
