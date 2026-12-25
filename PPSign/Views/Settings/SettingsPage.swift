//
//  SettingsPage.swift
//  PPSign
//
//  Created by Ryuk
//

import SwiftUI

struct SettingsRoute: Hashable {
	let page: SettingsPage
	var focus: String?
}

enum SettingsPage: CaseIterable {
	case about
	case appearance
	case tabBar
	case notifications
	case sources
	case downloads
	case selfUpdates
	case appUpdates
	case certificates
	case appleID
	case signingOptions
	case tweaks
	case installation
	case advanced
	case jit
	case filesCompression
	case webManager
	case storage
	case history
	case logs
	case backup
	case reset

	var title: String {
		switch self {
		case .about: .localized("About %@", arguments: Bundle.main.name)
		case .appearance: .localized("Appearance")
		case .tabBar: .localized("Tab Bar")
		case .notifications: .localized("Notifications")
		case .sources: .localized("Sources")
		case .downloads: .localized("Downloads")
		case .selfUpdates: .localized("PPSign Updates")
		case .appUpdates: .localized("App Updates")
		case .certificates: .localized("Certificates")
		case .appleID: .localized("Apple ID")
		case .signingOptions: .localized("Signing Options")
		case .tweaks: .localized("Tweaks")
		case .installation: .localized("Installation")
		case .advanced: .localized("Advanced")
		case .jit: .localized("JIT")
		case .filesCompression: .localized("Files & Compression")
		case .webManager: .localized("Web Manager")
		case .storage: .localized("Storage")
		case .history: .localized("History")
		case .logs: .localized("Activity Logs")
		case .backup: .localized("Backup & Restore")
		case .reset: .localized("Reset")
		}
	}

	var systemImage: String {
		switch self {
		case .about: "info.circle"
		case .appearance: "paintbrush"
		case .tabBar: "squares.below.rectangle"
		case .notifications: "bell.badge"
		case .sources: "globe.desk"
		case .downloads: "arrow.down.circle"
		case .selfUpdates: "arrow.triangle.2.circlepath"
		case .appUpdates: "app.badge.checkmark"
		case .certificates: "checkmark.seal"
		case .appleID: "person.crop.circle"
		case .signingOptions: "signature"
		case .tweaks: "syringe"
		case .installation: "arrow.down.app"
		case .advanced: "slider.horizontal.3"
		case .jit: "bolt.horizontal.circle"
		case .filesCompression: "archivebox"
		case .webManager: "externaldrive.badge.wifi"
		case .storage: "internaldrive"
		case .history: "clock"
		case .logs: "text.alignleft"
		case .backup: "clock.arrow.circlepath"
		case .reset: "trash"
		}
	}

	/// Each title needs a matching `settingsAnchor` in its page.
	var settings: [String] {
		let keys: [String] = switch self {
		case .about: []
		case .appearance: ["Menu Items", "Enable Liquid Glass"]
		case .tabBar: ["Open On Launch", "Show Names", "Shrink While Scrolling"]
		case .notifications: ["Success", "Info", "Errors", "Undo", "Style", "Position", "Countdown", "Duration", "When Busy", "Haptics", "History"]
		case .sources: ["Store Cell Appearance", "Layout", "Default View", "Hidden Apps", "Show App Counts", "News in All Repositories", "User-Agent", "Keep Sources Offline", "Refresh", "GitHub Token"]
		case .downloads: ["Show Progress", "Downloads Tab", "Keep Recent Downloads", "Open Downloads", "Icon Size", "Menu Color", "Fit Menu to Downloads", "Starts As", "Show in Sources Tab"]
		case .selfUpdates: ["All Versions", "Automatic Update Checks"]
		case .appUpdates: ["Check on Launch", "Show in Library", "Show Updates as Tab", "Update Count Badge", "Update From", "Skip Choice for One Source", "Group by App", "Show Update All", "Ignored Updates"]
		case .certificates: ["Expiry Reminders"]
		case .appleID: ["Development Certificates", "App ID Permissions"]
		case .signingOptions: ["Presets", "Display Names", "Identifiers", "Library Identifiers", "Show Logs While Signing", "PPQ Protection", "Merge Entitlements", "Keychain Isolation", "Block Sandbox Escape", "Remove App Groups", "Scan Before Signing", "Minimum Requirement", "Signing Type", "Injection Path", "Injection Folder", "Inject into Extensions", "Replace Existing Tweaks", "File Sharing", "iTunes File Sharing", "Pro Motion", "Game Mode", "iPad Fullscreen", "Fix File Picker", "Remove URL Scheme", "Remove Extensions", "Remove Provisioning", "Force Localize", "Auto Sign", "Install After Signing", "Delete After Signing", "Replace Substrate with ElleKit", "Disable Liquid Glass", "Enable iPhone Duo Support"]
		case .tweaks: []
		case .installation: ["Installation Type", "Server Type", "Use Server on Mobile Data", "Detect Failed Installs"]
		case .advanced: ["Pairing", "Loopback", "Device IP", "Start LocalDevVPN when needed"]
		case .jit: []
		case .filesCompression: ["Compression Level", "Compression Engine", "Show Sheet when Exporting", "Remember Last Export Location", "Import Folders"]
		case .webManager: ["Enable Server", "Port", "Require Password", "Keep Alive"]
		case .storage: ["Free Up Space", "Automatic Cleanup"]
		case .history: []
		case .logs: []
		case .backup: ["Create Backup", "Restore from Backup"]
		case .reset: ["Reset Work Cache", "Reset Network Cache", "Reset Sources", "Reset Signed Apps", "Reset Imported Apps", "Reset Tweaks", "Reset Certificates", "Reset Settings", "Reset All"]
		}
		return keys.map { .localized($0) }
	}

	@ViewBuilder
	var destination: some View {
		switch self {
		case .about: AboutView()
		case .appearance: AppearanceView()
		case .tabBar: TabBarSettingsView()
		case .notifications: ToastSettingsView()
		case .sources: SourcesSettingsView()
		case .downloads: DownloadsSettingsView()
		case .selfUpdates: UpdatesSettingsView()
		case .appUpdates: AppUpdatesSettingsView()
		case .certificates: CertificatesView()
		case .appleID: AppleIDSettingsView()
		case .signingOptions: ConfigurationView()
		case .tweaks: TweakLibraryList().navigationTitle(.localized("Tweaks"))
		case .installation: InstallationView()
		case .advanced: AdvancedSettingsView()
		case .jit: JITView()
		case .filesCompression: FilesCompressionView()
		case .webManager: WebManagerView()
		case .storage: StorageView()
		case .history: InstallHistoryView()
		case .logs: LogsHistoryView()
		case .backup: BackupView()
		case .reset: ResetView()
		}
	}
}
