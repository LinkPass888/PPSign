//
//  DebArchive.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

enum DebArchive {
	/// Unpacks the `.deb`'s `data.tar.*` into `directory` with the Rust streaming
	/// extractor (`si_extract_deb`, which also handles `data.tar.zst`) and returns
	/// the directory to scan. Empty when the archive has no `data.tar`.
	static func extractData(from deb: URL, into directory: URL) async throws -> [URL] {
		try await Task.detached(priority: .utility) {
			try FileManager.default.createDirectoryIfNeeded(at: directory)
			do {
				try RustArchive.extractDeb(deb, to: directory)
				return [directory]
			} catch let error as RustArchive.ArchiveError where error.message.contains("no data.tar") {
				// Nothing injectable inside: keep the old behaviour of returning no roots.
				return []
			}
		}.value
	}
}
