//
//  LoopbackImportServer.swift
//  PPSignShareExtension
//
//  Minimal loopback-only HTTP/1.1 file server built on Network.framework
//  (`NWListener`). Used only when no App Group container is available: the
//  Share Extension serves the staged files over 127.0.0.1 and the main app
//  streams them to disk, then calls `/<token>/done` so the extension can exit.
//

import Foundation
import Network
import Darwin

enum LoopbackServerError: Error, LocalizedError {
	case noPort
	case cancelled
	case timedOut

	var errorDescription: String? {
		switch self {
		case .noPort:
			return "The loopback listener did not bind a port."
		case .cancelled:
			return "The loopback listener was cancelled."
		case .timedOut:
			return "The loopback listener timed out."
		}
	}
}

final class LoopbackImportServer: @unchecked Sendable {
	struct Item {
		let url: URL
		let name: String
	}

	private static let chunkSize = 256 * 1024
	private static let maxRequestHeaderBytes = 64 * 1024

	private let token: String
	private let items: [Item]
	private let queue = DispatchQueue(label: "com.linkpass.ppsign.shareextension.loopback")

	private var listener: NWListener?
	private var connections: [NWConnection] = []
	private var _didFinish = false
	private var _stopped = false

	/// Called once when the main app signals `/<token>/done`.
	var onDone: (() -> Void)?

	init(token: String, items: [Item]) {
		self.token = token
		self.items = items
	}

	// MARK: - Lifecycle

	/// Starts listening on an ephemeral port bound to 127.0.0.1 only.
	/// Blocks the caller until the listener is ready (or throws).
	func start(timeout: TimeInterval = 5) throws -> UInt16 {
		let parameters = NWParameters.tcp
		parameters.allowLocalEndpointReuse = true
		// Pin the listener to the loopback address: never reachable from the
		// LAN. `.any` asks the system for a random free high port.
		parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
			host: "127.0.0.1",
			port: .any
		)

		let listener = try NWListener(using: parameters)
		self.listener = listener

		let ready = DispatchSemaphore(value: 0)
		let result = StartResultBox()

		listener.stateUpdateHandler = { [weak listener] state in
			switch state {
			case .ready:
				if let port = listener?.port?.rawValue, port != 0 {
					if result.setIfEmpty(.success(port)) { ready.signal() }
				} else if result.setIfEmpty(.failure(LoopbackServerError.noPort)) {
					ready.signal()
				}
			case .failed(let error):
				if result.setIfEmpty(.failure(error)) { ready.signal() }
			case .cancelled:
				if result.setIfEmpty(.failure(LoopbackServerError.cancelled)) { ready.signal() }
			default:
				break
			}
		}

		listener.newConnectionHandler = { [weak self] connection in
			self?.accept(connection)
		}

		listener.start(queue: queue)

		if ready.wait(timeout: .now() + timeout) == .timedOut {
			listener.cancel()
			throw LoopbackServerError.timedOut
		}
		return try result.get().get()
	}

	/// Stops the listener and drops every open connection.
	func stop() {
		queue.async { [weak self] in
			guard let self, !self._stopped else { return }
			self._stopped = true
			self.listener?.stateUpdateHandler = nil
			self.listener?.newConnectionHandler = nil
			self.listener?.cancel()
			self.listener = nil
			for connection in self.connections {
				connection.cancel()
			}
			self.connections.removeAll()
		}
	}

	// MARK: - Connections

	private func accept(_ connection: NWConnection) {
		// newConnectionHandler runs on `queue`.
		if _stopped {
			connection.cancel()
			return
		}
		connections.append(connection)
		connection.stateUpdateHandler = { [weak self, weak connection] state in
			switch state {
			case .failed, .cancelled:
				guard let self, let connection else { return }
				self.connections.removeAll { $0 === connection }
			default:
				break
			}
		}
		connection.start(queue: queue)

		receive(RequestState(connection: connection))
	}

	private func receive(_ state: RequestState) {
		let connection = state.connection
		connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
			guard let self else { return }
			if let data, !data.isEmpty {
				state.buffer.append(data)
			}
			let terminator = Data("\r\n\r\n".utf8)
			if let range = state.buffer.range(of: terminator) {
				let headerData = state.buffer.subdata(in: state.buffer.startIndex..<range.lowerBound)
				let header = String(decoding: headerData, as: UTF8.self)
				self.handle(header: header, state: state)
				return
			}
			if error != nil || isComplete || state.buffer.count > Self.maxRequestHeaderBytes {
				connection.cancel()
				return
			}
			self.receive(state)
		}
	}

	private func handle(header: String, state: RequestState) {
		let connection = state.connection
		let requestLine = header.components(separatedBy: "\r\n").first ?? ""
		let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
		guard parts.count >= 2 else {
			sendSimpleResponse(connection, status: "400 Bad Request", body: "Bad Request")
			return
		}

		let method = parts[0].uppercased()
		let rawTarget = String(parts[1])
		let rawPath = rawTarget.components(separatedBy: "?").first ?? rawTarget
		let segments = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

		guard let pathToken = segments.first, pathToken == token else {
			sendSimpleResponse(connection, status: "403 Forbidden", body: "Forbidden")
			return
		}
		guard segments.count >= 2 else {
			sendSimpleResponse(connection, status: "404 Not Found", body: "Not Found")
			return
		}

		if segments[1] == "done" {
			finishFromClient(connection)
			return
		}

		guard let index = Int(segments[1]), index >= 0, index < items.count else {
			sendSimpleResponse(connection, status: "404 Not Found", body: "Not Found")
			return
		}
		guard method == "GET" else {
			sendSimpleResponse(connection, status: "405 Method Not Allowed", body: "Method Not Allowed")
			return
		}
		serve(items[index], on: connection)
	}

	private func finishFromClient(_ connection: NWConnection) {
		let body = Data("OK".utf8)
		let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
		var payload = Data(header.utf8)
		payload.append(body)
		connection.send(content: payload, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
			connection.cancel()
			guard let self else { return }
			self.queue.async {
				guard !self._didFinish else { return }
				self._didFinish = true
				self.onDone?()
			}
		})
	}

	private func sendSimpleResponse(_ connection: NWConnection, status: String, body: String) {
		let bodyData = Data(body.utf8)
		let header = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
		var payload = Data(header.utf8)
		payload.append(bodyData)
		connection.send(content: payload, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { _ in
			connection.cancel()
		})
	}

	// MARK: - File streaming

	private func serve(_ item: Item, on connection: NWConnection) {
		let fileHandle: FileHandle
		let size: UInt64
		do {
			fileHandle = try FileHandle(forReadingFrom: item.url)
			let attributes = try FileManager.default.attributesOfItem(atPath: item.url.path)
			size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
		} catch {
			sendSimpleResponse(connection, status: "404 Not Found", body: "Not Found")
			return
		}

		let header = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n"
		connection.send(content: Data(header.utf8), contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] error in
			guard let self else {
				try? fileHandle.close()
				connection.cancel()
				return
			}
			if error != nil || size == 0 {
				try? fileHandle.close()
				connection.cancel()
				return
			}
			self.sendNextChunk(fileHandle: fileHandle, remaining: size, on: connection)
		})
	}

	/// Sends the file in 256 KB chunks, reading the next chunk only after the
	/// previous one was processed by the network (`contentProcessed`), so peak
	/// memory stays at a few hundred KB even for a 1 GB+ file.
	private func sendNextChunk(fileHandle: FileHandle, remaining: UInt64, on connection: NWConnection) {
		if remaining == 0 {
			try? fileHandle.close()
			connection.cancel()
			return
		}

		let count = Int(min(UInt64(Self.chunkSize), remaining))
		let chunk: Data?
		do {
			chunk = try fileHandle.read(upToCount: count)
		} catch {
			chunk = nil
		}
		guard let chunk, !chunk.isEmpty else {
			try? fileHandle.close()
			connection.cancel()
			return
		}

		let left = remaining - UInt64(chunk.count)
		connection.send(content: chunk, contentContext: .defaultMessage, isComplete: left == 0, completion: .contentProcessed { [weak self] error in
			if error != nil {
				try? fileHandle.close()
				connection.cancel()
				return
			}
			if left == 0 {
				try? fileHandle.close()
				connection.cancel()
				return
			}
			self?.sendNextChunk(fileHandle: fileHandle, remaining: left, on: connection)
		})
	}
}

// MARK: - Helpers

private final class RequestState {
	let connection: NWConnection
	var buffer = Data()

	init(connection: NWConnection) {
		self.connection = connection
	}
}

private final class StartResultBox: @unchecked Sendable {
	private let lock = NSLock()
	private var result: Result<UInt16, Error>?

	@discardableResult
	func setIfEmpty(_ value: Result<UInt16, Error>) -> Bool {
		lock.lock()
		defer { lock.unlock() }
		guard result == nil else { return false }
		result = value
		return true
	}

	func get() -> Result<UInt16, Error> {
		lock.lock()
		defer { lock.unlock() }
		return result ?? .failure(LoopbackServerError.timedOut)
	}
}
