//
//  ErrorSummary.swift
//  RyukSign
//
//  Folds a multi-line engine error (the box-drawn rootcause report RustCore
//  prints) into the one specific reason a toast can show, while the activity
//  log keeps the whole report line by line.
//

import Foundation

enum ErrorSummary {
	/// Whether the app bundle still carries its `Watch` folder, which is what
	/// happens when "Remove Watch Placeholder" is turned off.
	static func hasWatchFolder(at bundle: URL?) -> Bool {
		guard let bundle else { return false }
		return FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Watch").path)
	}

	/// Guidance for an Apple ID signing failure on an app that still has its
	/// Watch folder: removing it is what makes the sign go through.
	static var watchPlaceholderHint: String {
		String.localized("The app still has its Watch folder. Turn on “Remove Watch Placeholder” in Signing Options and sign again.")
	}

	/// The toast text for an Apple ID signing failure: the engine's reason, with
	/// the Watch hint when the bundle still has a Watch folder.
	static func appleIDFailure(_ error: Error, appDirectory: URL?) -> String {
		let text = reason(error.localizedDescription)
		guard hasWatchFolder(at: appDirectory) else { return text }
		return "\(text) — \(watchPlaceholderHint)"
	}

	/// The innermost reason inside `message`.
	///
	/// Plain single-line messages come back unchanged (trimmed). A multi-line
	/// report loses its tree glyphs, source locations and outer wrapper
	/// ("sign_app failed: ● Failed to sign app"), keeping the deepest node and
	/// its `cause:` chain on one line.
	static func reason(_ message: String) -> String {
		let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
		let lines = message
			.split(whereSeparator: \.isNewline)
			.map { String($0).trimmingCharacters(in: .whitespaces) }
			.filter { !$0.isEmpty }

		guard let first = lines.first else { return trimmed }

		let isReport = lines.count > 1
			|| first.contains("●")
			|| first.hasPrefix("↳")
			|| first.hasPrefix("│")
			|| first.hasPrefix("├")
			|| first.hasPrefix("╰")
		guard isReport else { return first }

		var nodes: [String] = []
		var causes: [String] = []
		var plain: [String] = []
		var lastWasNode = false

		for line in lines {
			// "↳ cause: a: b: c" appended by RustCore's error_text.rs
			if line.hasPrefix("↳") {
				var text = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
				if text.lowercased().hasPrefix("cause:") {
					text = String(text.dropFirst("cause:".count)).trimmingCharacters(in: .whitespaces)
				}
				if !text.isEmpty { causes.append(text) }
				lastWasNode = false
				continue
			}

			// "● message", "├─ ● message", "╰─ ● message", or a wrapper with the
			// marker inline ("sign_app failed: ● Failed to sign app"). Whatever
			// precedes the marker is either tree glyphs or the outer wrapper the
			// caller replaces with its own title.
			if let marker = line.range(of: "●") {
				let text = String(line[marker.upperBound...]).trimmingCharacters(in: .whitespaces)
				if !text.isEmpty {
					nodes.append(text)
					lastWasNode = true
				}
				continue
			}

			// "│ wrapped text" continues the previous node; a bare "│" is a separator.
			if line.hasPrefix("│") {
				let rest = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
				if !rest.isEmpty, lastWasNode, !nodes.isEmpty {
					nodes[nodes.count - 1] += " " + rest
				}
				continue
			}

			// Source locations and other attached lines ("├ path:line").
			if line.hasPrefix("├") || line.hasPrefix("╰") || line.hasPrefix("─") {
				lastWasNode = false
				continue
			}

			plain.append(line)
			lastWasNode = false
		}

		// Multi-line text that is not a report (localized message with details):
		// keep every line on one line rather than dropping the leading sentence.
		if nodes.isEmpty, causes.isEmpty {
			let joined = plain.joined(separator: " ")
			return joined.isEmpty ? trimmed : joined
		}

		let leaf = nodes.last ?? plain.last
		let cause = causes.last
		let detail: String
		switch (leaf, cause) {
		case let (leaf?, cause?):
			if leaf.localizedCaseInsensitiveContains(cause) {
				detail = leaf
			} else if cause.localizedCaseInsensitiveContains(leaf) {
				detail = cause
			} else {
				detail = "\(leaf) — \(cause)"
			}
		case let (leaf?, nil):
			detail = leaf
		case let (nil, cause?):
			detail = cause
		case (nil, nil):
			detail = plain.joined(separator: " ")
		}
		return detail.isEmpty ? trimmed : detail
	}
}
