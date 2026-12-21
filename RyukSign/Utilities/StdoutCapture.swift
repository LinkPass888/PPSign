//
//  StdoutCapture.swift
//  RyukSign
//
//  Created by Ryuk
//

import Foundation

// Scoped stdout/stderr capture (restored on stop) so zsign's C output joins the signing log.
final class StdoutCapture {
	static let shared = StdoutCapture()
	private init() {}

	private let _queue = DispatchQueue(label: "app.ryuksign.stdoutcapture")
	private var _pipe: Pipe?
	private var _savedOut: Int32 = -1
	private var _savedErr: Int32 = -1
	private var _buffer = Data()
	/// Index of the next unread byte in `_buffer`. Advancing a cursor instead of
	/// removing each line from the front keeps consumption O(n).
	private var _cursor = 0
	private var _onLine: ((String) -> Void)?

	func start(_ onLine: @escaping (String) -> Void) {
		_queue.sync {
			guard _pipe == nil else { return }

			let pipe = Pipe()
			_onLine = onLine
			_savedOut = dup(STDOUT_FILENO)
			_savedErr = dup(STDERR_FILENO)

			let writeFd = pipe.fileHandleForWriting.fileDescriptor
			dup2(writeFd, STDOUT_FILENO)
			dup2(writeFd, STDERR_FILENO)
			_pipe = pipe

			pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
				let data = handle.availableData
				guard !data.isEmpty, let self else { return }
				self._queue.async { self._consume(data) }
			}
		}
	}

	func stop() {
		_queue.sync {
			guard let pipe = _pipe else { return }

			fflush(stdout)
			fflush(stderr)
			if _savedOut >= 0 { dup2(_savedOut, STDOUT_FILENO); close(_savedOut); _savedOut = -1 }
			if _savedErr >= 0 { dup2(_savedErr, STDERR_FILENO); close(_savedErr); _savedErr = -1 }

			pipe.fileHandleForReading.readabilityHandler = nil
			try? pipe.fileHandleForWriting.close()
			_consume(pipe.fileHandleForReading.readDataToEndOfFile())
			if _cursor < _buffer.count {
				_emit(_buffer.subdata(in: _cursor..<_buffer.count))
			}
			_buffer.removeAll(keepingCapacity: false)
			_cursor = 0

			try? pipe.fileHandleForReading.close()
			_pipe = nil
			_onLine = nil
		}
	}

	private func _consume(_ data: Data) {
		guard !data.isEmpty else { return }
		_buffer.append(data)

		let newline = Data([UInt8(ascii: "\n")])
		while let range = _buffer.range(of: newline, options: [], in: _cursor..<_buffer.count) {
			let line = _buffer.subdata(in: _cursor..<range.lowerBound)
			_cursor = range.upperBound
			_emit(line)
		}

		// Drop consumed bytes occasionally so the buffer stays bounded.
		if _cursor == _buffer.count {
			_buffer.removeAll(keepingCapacity: true)
			_cursor = 0
		} else if _cursor >= 64 * 1024 {
			_buffer = Data(_buffer[_cursor...])
			_cursor = 0
		}
	}

	private func _emit(_ data: Data) {
		guard
			let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
			!text.isEmpty
		else { return }
		_onLine?(text)
	}
}
