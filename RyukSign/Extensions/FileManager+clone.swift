//
//  FileManager+clone.swift
//  RyukSign
//
//  APFS copy-on-write cloning with a plain-copy fallback.
//

import Foundation
import Darwin

extension FileManager {
	/// Clones a file or directory tree with APFS copy-on-write (`clonefile`):
	/// near-instant and no extra disk space until a block is rewritten.
	/// Falls back to `copyItem` when cloning isn't possible (cross-volume,
	/// non-APFS, or the destination already exists).
	///
	/// - Returns: `true` when the copy-on-write clone succeeded.
	@discardableResult
	func cloneOrCopyItem(at srcURL: URL, to dstURL: URL) throws -> Bool {
		if clonefile(srcURL.path, dstURL.path, 0) == 0 {
			return true
		}
		try copyItem(at: srcURL, to: dstURL)
		return false
	}
}
