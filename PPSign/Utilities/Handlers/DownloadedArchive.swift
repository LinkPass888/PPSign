//
//  DownloadedArchive.swift
//  PPSign
//
//  Helpers for URL downloads that deliver a ZIP (e.g. GitHub Actions artifacts):
//  deciding whether a file should be unpacked as a plain ZIP, and finding the
//  `.ipa` / `.tipa` files inside the single extraction level.
//

import Foundation
import ZIPFoundation

enum DownloadedArchiveError: LocalizedError {
	case noIPA
	case extractionFailed(String)

	var errorDescription: String? {
		switch self {
		case .noIPA:
			return .localized("No IPA found in downloaded ZIP")
		case .extractionFailed(let reason):
			return .localized("Could not extract the downloaded ZIP: %@", arguments: reason)
		}
	}
}

enum DownloadedArchive {
	private static let _knownNonArchiveExtensions: Set<String> = ["ipa", "tipa", "deb", "plist", "dylib"]

	/// True when the downloaded file is a plain ZIP to unpack once and scan for IPAs.
	///
	/// `.ipa` itself is a ZIP, so a file with a known package extension is never
	/// treated as a plain ZIP. Otherwise a `.zip` extension, HTTP hints (Content-Type,
	/// Content-Disposition, presigned `rscd`/`rsct` params) or the ZIP magic bytes mark
	/// it as a ZIP, preferring the normal IPA import path when it already contains a
	/// top-level `Payload/*.app`.
	static func shouldExpandAsZip(fileURL: URL, isZipHint: Bool = false) -> Bool {
		let ext = fileURL.pathExtension.lowercased()
		if _knownNonArchiveExtensions.contains(ext) {
			return false
		}
		if ext == "zip" {
			return true
		}
		guard isZipHint || hasZipMagic(at: fileURL) else {
			return false
		}
		return !containsIPAPayload(at: fileURL)
	}

	/// Inspects the HTTP response and presigned URL for signs that the payload is a ZIP.
	/// Does not include the URL in any message: presigned URLs carry sensitive signatures.
	static func responseIndicatesZip(
		response: URLResponse?,
		sourceURL: URL,
		suggestedFileName: String? = nil
	) -> Bool {
		if sourceURL.pathExtension.lowercased() == "zip" {
			return true
		}
		if let suggestedFileName, suggestedFileName.lowercased().hasSuffix(".zip") {
			return true
		}

		if let http = response as? HTTPURLResponse {
			if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
			   contentType.contains("zip") {
				return true
			}
			if let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.removingPercentEncoding?.lowercased(),
			   disposition.contains("filename"),
			   disposition.contains(".zip") {
				return true
			}
		}

		if let components = URLComponents(url: sourceURL, resolvingAgainstBaseURL: false) {
			for item in components.queryItems ?? [] {
				let raw = item.value ?? ""
				let value = (raw.removingPercentEncoding ?? raw).lowercased()
				switch item.name.lowercased() {
				case "rscd":
					if value.contains("filename") && value.contains(".zip") {
						return true
					}
				case "rsct":
					if value.contains("zip") {
						return true
					}
				default:
					break
				}
			}
		}
		return false
	}

	private static func hasZipMagic(at url: URL) -> Bool {
		guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
		defer { try? handle.close() }
		guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
		let bytes = [UInt8](data)
		guard bytes[0] == 0x50, bytes[1] == 0x4B else { return false }
		return (bytes[2] == 0x03 && bytes[3] == 0x04) || (bytes[2] == 0x05 && bytes[3] == 0x06)
	}

	/// Checks whether the archive has a top-level `Payload/*.app` entry (an IPA/TIPA package).
	private static func containsIPAPayload(at url: URL) -> Bool {
		guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
		for entry in archive {
			let components = entry.path.split(separator: "/", omittingEmptySubsequences: true)
			guard components.count >= 2 else { continue }
			if components[0].lowercased() == "payload",
			   components[1].lowercased().hasSuffix(".app") {
				return true
			}
		}
		return false
	}

	/// True for a zip around `.ipa` / `.tipa` files, like a GitHub Actions artifact
	/// (as opposed to an IPA itself, which also has a `Payload/` folder).
	static func wrapsApps(_ url: URL) -> Bool {
		guard let archive = try? Archive(url: url, accessMode: .read) else { return false }
		var hasPayload = false
		var hasPackage = false
		for entry in archive {
			let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
			if parts.contains(where: { $0 == "__MACOSX" }) || parts.last?.hasPrefix("._") == true {
				continue
			}
			if parts.first?.lowercased() == "payload" { hasPayload = true }
			let ext = (entry.path as NSString).pathExtension.lowercased()
			if ext == "ipa" || ext == "tipa" { hasPackage = true }
		}
		return !hasPayload && hasPackage
	}

	/// Recursively finds `.ipa` / `.tipa` files in an extracted directory.
	/// Nested archives are left alone: the ZIP is only ever expanded once.
	static func findIPAs(in directory: URL) -> [URL] {
		let fileManager = FileManager.default
		guard let enumerator = fileManager.enumerator(
			at: directory,
			includingPropertiesForKeys: [.isRegularFileKey],
			options: [.skipsHiddenFiles]
		) else {
			return []
		}

		var results: [URL] = []
		for case let item as URL in enumerator {
			let components = item.pathComponents
			if components.contains("__MACOSX") || item.lastPathComponent.hasPrefix("._") {
				continue
			}
			let ext = item.pathExtension.lowercased()
			guard ext == "ipa" || ext == "tipa" else { continue }
			let values = try? item.resourceValues(forKeys: [.isRegularFileKey])
			if values?.isRegularFile == true {
				results.append(item)
			}
		}
		return results.sorted {
			$0.path.localizedStandardCompare($1.path) == .orderedAscending
		}
	}
}
