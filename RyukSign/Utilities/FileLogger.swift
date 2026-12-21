//
//  FileLogger.swift
//  RyukSign
//
//  Lightweight append-only logger that writes to the app's Documents folder so a user can
//  pull it over USB (Documents is exposed via UIFileSharingEnabled) or via Web Manager.
//  Mirrors to OSLog. Used to debug signing/tweak issues that otherwise vanish on device.
//

import Foundation
import OSLog

enum FileLogger {
	private static let _queue = DispatchQueue(label: "app.ryuksign.filelogger")
	private static let _fm = FileManager.default
	private static let _maxBytes: UInt64 = 2 * 1024 * 1024 // rotate at ~2 MB

	private static let _timestampFormatter: ISO8601DateFormatter = {
		let f = ISO8601DateFormatter()
		f.formatOptions = [.withInternetDateTime]
		f.timeZone = .current
		return f
	}()

	// Keep one handle open and track the size in memory; only touched on `_queue`.
	private static var _handle: FileHandle?
	private static var _handleURL: URL?
	private static var _size: UInt64 = 0

	/// `Documents/Logs/ryuksign.log`
	static var logFileURL: URL {
		_fm.logs.appendingPathComponent("ryuksign.log")
	}

	private static var _rotatedFileURL: URL {
		logFileURL.deletingPathExtension().appendingPathExtension("1.log")
	}

	static func log(_ message: String, category: String = "general") {
		Logger.misc.info("[\(category, privacy: .public)] \(message, privacy: .public)")
		_queue.async {
			let data = Data("\(_timestamp()) [\(category)] \(message)\n".utf8)
			let url = logFileURL
			do {
				try _fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
				if _handle == nil || _handleURL != url {
					try _openHandle(for: url)
				}
				if _size > _maxBytes {
					_rotateIfNeeded(url)
					try _openHandle(for: url)
				}
				if let handle = _handle {
					try handle.write(contentsOf: data)
				}
				_size += UInt64(data.count)
			} catch {
				_closeHandle()
				_size = 0
				if (try? data.write(to: url, options: .atomic)) == nil {
					Logger.misc.error("FileLogger write failed: \(error.localizedDescription)")
				}
			}
		}
	}

	static func error(_ message: String, category: String = "general") {
		log("ERROR: \(message)", category: category)
	}

	/// Current log contents (for an in-app share/export).
	static func read() -> String {
		(try? String(contentsOf: logFileURL, encoding: .utf8)) ?? ""
	}

	/// Full history including the rotated file, oldest first.
	static func readAll() -> String {
		let rotated = (try? String(contentsOf: _rotatedFileURL, encoding: .utf8)) ?? ""
		return rotated + read()
	}

	static func clear() {
		_queue.async {
			_closeHandle()
			_size = 0
			try? _fm.removeItem(at: logFileURL)
			try? _fm.removeItem(at: _rotatedFileURL)
		}
	}

	// MARK: Internal

	private static func _openHandle(for url: URL) throws {
		_closeHandle()
		if !_fm.fileExists(atPath: url.path) {
			_ = _fm.createFile(atPath: url.path, contents: nil)
			_size = 0
		} else {
			let attrs = try? _fm.attributesOfItem(atPath: url.path)
			_size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
		}
		let handle = try FileHandle(forWritingTo: url)
		try handle.seekToEnd()
		_handle = handle
		_handleURL = url
	}

	private static func _closeHandle() {
		try? _handle?.close()
		_handle = nil
		_handleURL = nil
	}

	private static func _rotateIfNeeded(_ url: URL) {
		_closeHandle()
		let rotated = url.deletingPathExtension().appendingPathExtension("1.log")
		try? _fm.removeItem(at: rotated)
		try? _fm.moveItem(at: url, to: rotated)
		_size = 0
	}

	private static func _timestamp() -> String {
		_timestampFormatter.string(from: Date())
	}
}
