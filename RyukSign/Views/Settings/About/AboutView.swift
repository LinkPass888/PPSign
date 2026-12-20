//
//  AboutView.swift
//  RyukSign
//
//  Created by samara on 30.04.2025.
//

import SwiftUI
import NimbleViews
import UIKit

// MARK: - Extension: Model
extension AboutView {
	struct CreditsModel: Codable, Hashable {
		let name: String?
		let desc: String?
		let github: String
	}
}

// MARK: - View
struct AboutView: View {
	// Hardcoded: upstream's creditsv2.json now 404s.
	private let _credits: [CreditsModel] = [
		.init(name: "Ryuk", desc: "RyukSign — upstream project", github: "faroukbmiled"),
		.init(name: "claration", desc: "Feather — original project", github: "claration"),
		.init(name: "Asami", desc: "Developer", github: "Nyasami"),
		.init(name: "Lakhan Lothiyi", desc: "AltStore Repositories", github: "llsc12"),
		.init(name: "FrizzleM", desc: "SideInstaller — Apple ID signing engine", github: "FrizzleM"),
	]

	private let _sourceURL = "https://github.com/LinkPass888/PPSign"
	private let _upstreamURL = "https://github.com/claration/Feather"
	private let _licenseURL = "https://github.com/LinkPass888/PPSign/blob/main/LICENSE"

	// MARK: Body
	var body: some View {
		NBList(.localized("About")) {
			Section {
				VStack {
					FRAppIconView(size: 72)

					Text(Bundle.main.name)
						.font(.largeTitle)
						.bold()
						.foregroundStyle(Color.accentColor)

					HStack(spacing: 4) {
						Text(.localized("Version"))
						Text(Bundle.main.version)
					}
					.font(.footnote)
					.foregroundStyle(.secondary)
				}
			}
			.frame(maxWidth: .infinity)
			.listRowBackground(EmptyView())


			NBSection(.localized("Feedback & Community")) {
				Button(.localized("Submit Feedback"), systemImage: "exclamationmark.bubble") {
					let bugAction: UIAlertAction = .init(title: .localized("Bug Report"), style: .default) { _ in
						UIApplication.open(_makeGitHubIssueURL(url: _sourceURL))
					}
					let chooseAction: UIAlertAction = .init(title: .localized("Other"), style: .default) { _ in
						UIApplication.open(URL(string: "\(_sourceURL)/issues/new/choose")!)
					}
					UIAlertController.showAlertWithCancel(
						title: .localized("Submit Feedback"),
						message: nil,
						actions: [bugAction, chooseAction]
					)
				}
				Button(.localized("Telegram Channel"), systemImage: "paperplane") {
					UIApplication.open("https://t.me/linkpass666")
				}
			}

			NBSection(.localized("Credits")) {
				ForEach(_credits, id: \.github) { credit in
					_credit(name: credit.name, desc: credit.desc, github: credit.github)
				}
			}

			NBSection(.localized("Source & License")) {
				Button(.localized("Source Code"), systemImage: "chevron.left.forwardslash.chevron.right") {
					UIApplication.open(_sourceURL)
				}
				Button(.localized("License (GPL-3.0)"), systemImage: "doc.text") {
					UIApplication.open(_licenseURL)
				}
				Button(.localized("Based on Feather"), systemImage: "arrow.triangle.branch") {
					UIApplication.open(_upstreamURL)
				}
				Button(.localized("SideInstaller by FrizzleM"), systemImage: "person.crop.circle.badge.checkmark") {
					UIApplication.open("https://github.com/FrizzleM/SideInstaller")
				}
			} footer: {
				Text(.localized("RyukSign is free software under the GPL-3.0 license, derived from Feather by claration. The complete corresponding source is available at the Source Code link above."))
			}
		}
	}
}

// MARK: - Extension: view
extension AboutView {
	@ViewBuilder
	private func _credit(
		name: String?,
		desc: String?,
		github: String
	) -> some View {
		Button {
			UIApplication.open("https://github.com/\(github)")
		} label: {
			HStack {
				FRIconCellView(
					title: name ?? github,
					subtitle: desc ?? "",
					iconUrl: URL(string: "https://github.com/\(github).png")!,
					size: 45,
					isCircle: true
				)

				Image(systemName: "arrow.up.right")
					.foregroundColor(.secondary.opacity(0.65))
			}
		}
	}

	private func _makeGitHubIssueURL(url: String) -> String {
        var configurationSection = "### App Configuration:\n"
		
        switch UserDefaults.standard.integer(forKey: "Feather.installationMethod") {
        case 0: // Server
            let serverMethod = UserDefaults.standard.integer(forKey: "Feather.serverMethod")
            let ipFix = UserDefaults.standard.bool(forKey: "Feather.ipFix")
            let serverType = (serverMethod == 0) ? "Fully Local" : "Semi Local"
            configurationSection += "- Install method: `Server`\n"
            configurationSection += "  - Server type: `\(serverType)`\n"
            configurationSection += "  - IP Fix: `\(ipFix)`\n"
        case 1: // idevice
            let pairingPath = HeartbeatManager.pairingFile()
            let pairingExists = FileManager.default.fileExists(atPath: pairingPath)
            let pairingStatus = pairingExists ? "`Present`" : "`Not Present`"
            configurationSection += "- Install method: `idevice`\n"
            configurationSection += "  - Pairing file: \(pairingStatus)\n"
        default:
            configurationSection += "- Install method: `Unknown`\n"
        }
        
        let body = """
		### Device Information
		- Device: `\(MobileGestalt().getStringForName("PhysicalHardwareNameString") ?? "Unknown")`
		- iOS Version: `\(UIDevice.current.systemVersion)`
		- App Version: `\(Bundle.main.version)`
		
		\(configurationSection)
		
		### Issue Description
		<!-- Describe your issue here -->
		
		### Steps to Reproduce
		1. 
		2. 
		3. 
		
		### Expected Behavior
		
		### Actual Behavior
		"""
        let encodedTitle = "[Bug] replace this with a descriptive title "
			.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encodedBody = body
			.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return "\(url)/issues/new?template=bug.yml&title=\(encodedTitle)&text=\(encodedBody)"
    }
}
