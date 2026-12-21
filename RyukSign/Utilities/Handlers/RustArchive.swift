//
//  RustArchive.swift
//  PPSign
//
//  Parallel zip extraction / creation in the Rust core, replacing the
//  single-threaded Swift Zip backend on the hot paths.
//

import Foundation
import SideInstallerFFI

enum RustArchive {
	struct ArchiveError: Error, LocalizedError {
		let message: String
		var errorDescription: String? { message }
	}

	private final class ProgressBox {
		let handler: (Double) -> Void
		init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
	}

	static func extract(_ zip: URL, to dest: URL, progress: ((Double) -> Void)? = nil) throws {
		let box = progress.map(ProgressBox.init)
		let ctx = box.map { Unmanaged.passUnretained($0).toOpaque() }
		var error: UnsafeMutablePointer<CChar>?
		let rc = si_archive_extract(zip.path, dest.path, { ctx, fraction in
			guard let ctx else { return }
			Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().handler(fraction)
		}, ctx, &error)
		if rc != 0 {
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			throw ArchiveError(message: message)
		}
	}

	static func zip(_ dir: URL, to dest: URL, store: Bool, progress: ((Double) -> Void)? = nil) throws {
		let box = progress.map(ProgressBox.init)
		let ctx = box.map { Unmanaged.passUnretained($0).toOpaque() }
		var error: UnsafeMutablePointer<CChar>?
		let rc = si_archive_zip(dir.path, dest.path, store ? 1 : 0, { ctx, fraction in
			guard let ctx else { return }
			Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().handler(fraction)
		}, ctx, &error)
		if rc != 0 {
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			throw ArchiveError(message: message)
		}
	}

	/// Unpacks the `data.tar.*` (gzip, xz, lzma, bzip2 or zstd) of a `.deb` into
	/// `dir` with the Rust streaming extractor (`si_extract_deb`).
	static func extractDeb(_ deb: URL, to dir: URL) throws {
		var error: UnsafeMutablePointer<CChar>?
		let rc = si_extract_deb(deb.path, dir.path, &error)
		if rc != 0 {
			let message = error.map { String(cString: $0) } ?? "rc=\(rc)"
			if let error { si_string_free(error) }
			throw ArchiveError(message: message)
		}
	}
}
