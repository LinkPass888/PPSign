//
//  GitHubSource.swift
//  PPSign
//
//  GitHub repositories as sources: paste a repository link and its
//  releases with IPA assets become a browsable source.
//

import Foundation
import Security
import AltSourceKit

// MARK: - Repository reference
struct GitHubRepositoryRef: Equatable, Hashable {
	let owner: String
	let name: String

	var slug: String { "\(owner)/\(name)" }
	var webURL: URL { URL(string: "https://github.com/\(slug)")! }
	var avatarURL: URL { URL(string: "https://github.com/\(owner).png?size=200")! }
	var sourceIdentifier: String { "github.\(owner.lowercased()).\(name.lowercased())" }

	/// Parses `github.com/owner/repo` links (extra path components such as
	/// `/releases` are ignored). Returns nil for anything else, including
	/// direct file links like `.../raw/main/apps.json`, release asset
	/// downloads like `.../releases/download/<tag>/altstore.json`, and any
	/// direct `.json` file link.
	init?(url: URL) {
		guard
			url.scheme == "https",
			url.host?.lowercased() == "github.com",
			url.user == nil, url.password == nil
		else { return nil }

		let parts = url.path.split(separator: "/").map(String.init)
		guard parts.count >= 2 else { return nil }
		// Direct file links (raw/blob, release asset downloads, or any
		// `.json` file) are real source URLs, not repositories.
		if parts.count >= 3, parts[2] == "raw" || parts[2] == "blob" {
			return nil
		}
		if parts.count >= 4, parts[2] == "releases", parts[3] == "download" {
			return nil
		}
		if url.path.lowercased().hasSuffix(".json") {
			return nil
		}

		let repo = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
		let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
		guard [parts[0], repo].allSatisfy({
			!$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
		}) else { return nil }

		owner = parts[0]
		name = repo
	}

	init?(input: String) {
		let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
		let candidate = text.contains("://") ? text : "https://github.com/" + text
		guard let url = URL(string: candidate) else { return nil }
		self.init(url: url)
	}
}

// MARK: - Token (Keychain)
enum GitHubTokenStore {
	private static let service = "com.linkpass.ppsign.github"
	private static let account = "personal-access-token"

	/// Prefilled fine-grained token creation: only Contents and Metadata
	/// read, which is all PPSign needs to list releases and download IPAs.
	static let createTokenURL = URL(string: "https://github.com/settings/personal-access-tokens/new?name=PPSign&description=Read+releases+and+download+IPAs+in+PPSign&expires_in=366&contents=read&metadata=read")!

	static var token: String? {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account,
			kSecReturnData as String: true,
			kSecMatchLimit as String: kSecMatchLimitOne
		]
		var item: CFTypeRef?
		guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
			  let data = item as? Data,
			  let value = String(data: data, encoding: .utf8),
			  !value.isEmpty
		else { return nil }
		return value
	}

	@discardableResult
	static func save(_ token: String) -> Bool {
		let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !value.isEmpty else { return delete() }
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account
		]
		let attributes: [String: Any] = [
			kSecValueData as String: Data(value.utf8),
			kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
		]
		let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
		if status == errSecItemNotFound {
			return SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess
		}
		return status == errSecSuccess
	}

	@discardableResult
	static func delete() -> Bool {
		let query: [String: Any] = [
			kSecClass as String: kSecClassGenericPassword,
			kSecAttrService as String: service,
			kSecAttrAccount as String: account
		]
		let status = SecItemDelete(query as CFDictionary)
		return status == errSecSuccess || status == errSecItemNotFound
	}

	/// Checks the saved token against the GitHub API and reports the
	/// account and remaining core rate limit.
	static func verify() async -> Result<(login: String, remaining: Int), GitHubSourceError> {
		var request = URLRequest(url: URL(string: "https://api.github.com/user")!)
		authorize(&request)
		guard let (data, response) = try? await URLSession.shared.data(for: request),
			  let http = response as? HTTPURLResponse else {
			return .failure(.requestFailed(0))
		}
		guard http.statusCode == 200,
			  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
			  let login = object["login"] as? String else {
			return .failure(.requestFailed(http.statusCode))
		}
		let remaining = Int(http.value(forHTTPHeaderField: "X-RateLimit-Remaining") ?? "") ?? 0
		return .success((login, remaining))
	}

	/// Applies the saved token, if any, to a GitHub API request.
	static func authorize(_ request: inout URLRequest) {
		request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
		request.setValue("PPSign", forHTTPHeaderField: "User-Agent")
		if let token {
			request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
		}
	}
}

// MARK: - Releases
enum GitHubSourceError: LocalizedError {
	case requestFailed(Int)
	case noIPAReleases

	var errorDescription: String? {
		switch self {
		case .requestFailed(let code) where code == 401:
			return .localized("GitHub rejected the saved token. Check it in Settings → Sources → GitHub Token.")
		case .requestFailed(let code) where code == 403 || code == 429:
			return .localized("GitHub rate limit reached. Add a token in Settings → Sources → GitHub Token, or try again later.")
		case .requestFailed(404):
			return .localized("Repository not found. Check the link, and make sure it is public or your token can access it.")
		case .requestFailed(let code):
			return .localized("GitHub request failed (%lld).", arguments: code)
		case .noIPAReleases:
			return .localized("This repository has no releases with an IPA file.")
		}
	}
}

private struct GitHubRelease: Decodable {
	struct Asset: Decodable {
		let name: String
		let size: Int64
		let browserDownloadURL: URL

		enum CodingKeys: String, CodingKey {
			case name, size
			case browserDownloadURL = "browser_download_url"
		}

		var isIPA: Bool { name.lowercased().hasSuffix(".ipa") }
	}

	let tagName: String
	let name: String?
	let draft: Bool
	let prerelease: Bool
	let publishedAt: String?
	let body: String?
	let assets: [Asset]

	enum CodingKeys: String, CodingKey {
		case name, draft, prerelease, body, assets
		case tagName = "tag_name"
		case publishedAt = "published_at"
	}

	var ipaAssets: [Asset] { assets.filter(\.isIPA) }
	var version: String {
		tagName.hasPrefix("v") || tagName.hasPrefix("V") ? String(tagName.dropFirst()) : tagName
	}
}

enum GitHubSource {
	/// Fetches releases and synthesizes an AltStore repository from them.
	/// Returns the repository plus its JSON form for the source cache.
	static func fetchRepository(_ repository: GitHubRepositoryRef) async throws -> (ASRepository, Data) {
		let url = URL(string: "https://api.github.com/repos/\(repository.slug)/releases?per_page=30")!
		var request = URLRequest(url: url)
		request.timeoutInterval = 30
		request.cachePolicy = .reloadIgnoringLocalCacheData
		GitHubTokenStore.authorize(&request)

		let (data, response) = try await URLSession.shared.data(for: request)
		guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
			throw GitHubSourceError.requestFailed((response as? HTTPURLResponse)?.statusCode ?? 0)
		}

		let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
			.filter { !$0.draft && !$0.ipaAssets.isEmpty }
		guard !releases.isEmpty else { throw GitHubSourceError.noIPAReleases }

		let json = try synthesizeJSON(repository: repository, releases: releases)
		return (try JSONDecoder().decode(ASRepository.self, from: json), json)
	}

	/// Groups IPA assets by name with version numbers stripped, so variants
	/// (e.g. standard / TrollStore builds) become separate apps while the
	/// same asset across releases becomes versions of one app.
	private static func synthesizeJSON(repository: GitHubRepositoryRef, releases: [GitHubRelease]) throws -> Data {
		struct Entry {
			var displayName: String
			var versions: [[String: Any]] = []
		}
		var groups: [String: Entry] = [:]
		var order: [String] = []

		for release in releases {
			for asset in release.ipaAssets {
				let key = normalizedAssetName(asset.name)
				if groups[key] == nil {
					groups[key] = Entry(displayName: displayName(forAsset: asset.name, repository: repository))
					order.append(key)
				}
				var version: [String: Any] = [
					"version": release.version,
					"downloadURL": asset.browserDownloadURL.absoluteString,
					"size": asset.size
				]
				if let publishedAt = release.publishedAt { version["date"] = publishedAt }
				if let body = release.body, !body.isEmpty { version["localizedDescription"] = body }
				groups[key]?.versions.append(version)
			}
		}

		let singleApp = order.count == 1
		let apps: [[String: Any]] = order.map { key in
			let entry = groups[key]!
			let latest = entry.versions.first ?? [:]
			var app: [String: Any] = [
				"name": singleApp ? repository.name : entry.displayName,
				// Placeholder: the real bundle ID is only known after the
				// IPA is downloaded, so update matching by bundle ID does
				// not apply to GitHub sources yet.
				"bundleIdentifier": "\(repository.sourceIdentifier).\(key)",
				"developerName": repository.owner,
				"iconURL": repository.avatarURL.absoluteString,
				"versions": entry.versions
			]
			if let version = latest["version"] { app["version"] = version }
			if let date = latest["date"] { app["versionDate"] = date }
			if let downloadURL = latest["downloadURL"] { app["downloadURL"] = downloadURL }
			if let size = latest["size"] { app["size"] = size }
			if let description = latest["localizedDescription"] { app["localizedDescription"] = description }
			return app
		}

		let object: [String: Any] = [
			"name": repository.slug,
			"identifier": repository.sourceIdentifier,
			"subtitle": "GitHub releases",
			"website": repository.webURL.absoluteString,
			"iconURL": repository.avatarURL.absoluteString,
			"sourceURL": repository.webURL.absoluteString,
			"apps": apps,
			"news": []
		]
		return try JSONSerialization.data(withJSONObject: object)
	}

	private static func normalizedAssetName(_ name: String) -> String {
		var stem = (name as NSString).deletingPathExtension.lowercased()
		stem = stem.replacingOccurrences(
			of: #"v?\d+(?:[._-]\d+)*(?:-[a-z]+\d*)?"#,
			with: "",
			options: .regularExpression
		)
		stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
		return stem.isEmpty ? "app" : stem
	}

	private static func displayName(forAsset name: String, repository: GitHubRepositoryRef) -> String {
		let stem = (name as NSString).deletingPathExtension
		let cleaned = stem
			.replacingOccurrences(of: #"[-_]?v?\d+(?:[._-]\d+)*"#, with: "", options: .regularExpression)
			.trimmingCharacters(in: CharacterSet(charactersIn: "-_. "))
		return cleaned.isEmpty ? repository.name : cleaned
	}
}
