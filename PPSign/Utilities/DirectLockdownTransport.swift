//
//  DirectLockdownTransport.swift
//  PPSign
//
//  Direct (no VPN) access to this device's lockdownd over a local network
//  interface. On supported systems lockdownd accepts connections from the
//  device's own Wi-Fi or personal-hotspot address, so a Classic pairing
//  record is enough to talk to it without a loopback tunnel.
//

import Foundation
import Darwin

struct DirectLockdownConnectError: Error {
	let message: String
}

enum DirectLockdownTransport {
	/// Result of a direct lockdown probe.
	struct ProbeResult {
		let isReachable: Bool
		let interfaceName: String?
		let localAddress: String?
		let errorMessage: String?
	}

	struct LocalInterface {
		let name: String
		let address: String
	}

	/// Local IPv4 interfaces eligible for direct lockdown, best first:
	/// Wi-Fi (`en0`), personal hotspot (`bridge100`), then any other
	/// non-loopback, non-point-to-point interface.
	static func localInterfaces() -> [LocalInterface] {
		var head: UnsafeMutablePointer<ifaddrs>?
		guard getifaddrs(&head) == 0 else { return [] }
		defer { freeifaddrs(head) }

		let requiredFlags = UInt32(IFF_UP) | UInt32(IFF_RUNNING)
		let excludedFlags = UInt32(IFF_LOOPBACK) | UInt32(IFF_POINTOPOINT)

		var wifi: [LocalInterface] = []
		var hotspot: [LocalInterface] = []
		var others: [LocalInterface] = []
		var cursor = head

		while let entry = cursor {
			cursor = entry.pointee.ifa_next
			guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else {
				continue
			}

			let flags = entry.pointee.ifa_flags
			guard flags & requiredFlags == requiredFlags, flags & excludedFlags == 0 else { continue }

			var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
			guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
				continue
			}
			let address = String(cString: host)
			guard address != "0.0.0.0" else { continue }

			let name = String(cString: entry.pointee.ifa_name)
			let interface = LocalInterface(name: name, address: address)
			switch name {
			case "en0": wifi.append(interface)
			case "bridge100": hotspot.append(interface)
			default: others.append(interface)
			}
		}
		return wifi + hotspot + others
	}

	/// The local IPv4 interface to dial lockdownd on directly: the best one
	/// available (Wi-Fi, then hotspot, then any other).
	static func bestInterface() -> LocalInterface? {
		localInterfaces().first
	}

	/// Opens a TCP socket to this device's lockdownd through the best local
	/// interface. Returns the connected (blocking) file descriptor, or `nil`.
	static func openSocket(port: UInt16 = 62078, timeout: TimeInterval = 2.0) -> Int32? {
		for interface in localInterfaces() {
			if case .success(let fd) = connect(interface: interface, port: port, timeout: timeout) {
				return fd
			}
		}
		return nil
	}

	/// Opens a TCP socket to lockdownd sourced from one specific interface,
	/// returning the connected (blocking) descriptor or the reason it failed.
	static func openSocket(
		interface: LocalInterface,
		port: UInt16 = 62078,
		timeout: TimeInterval = 2.5
	) -> Result<Int32, DirectLockdownConnectError> {
		switch connect(interface: interface, port: port, timeout: timeout) {
		case .success(let fd):
			return .success(fd)
		case .failure(let error):
			return .failure(error)
		}
	}

	/// Checks whether lockdownd answers directly on a local interface.
	static func probe(port: UInt16 = 62078, timeout: TimeInterval = 1.5) -> ProbeResult {
		let interfaces = localInterfaces()
		guard !interfaces.isEmpty else {
			return ProbeResult(
				isReachable: false,
				interfaceName: nil,
				localAddress: nil,
				errorMessage: "No available network interface"
			)
		}

		var lastInterface: LocalInterface?
		var lastError = "Connection failed"
		for interface in interfaces {
			lastInterface = interface
			switch connect(interface: interface, port: port, timeout: timeout) {
			case .success(let fd):
				close(fd)
				return ProbeResult(
					isReachable: true,
					interfaceName: interface.name,
					localAddress: interface.address,
					errorMessage: nil
				)
			case .failure(let error):
				lastError = error.message
			}
		}
		return ProbeResult(
			isReachable: false,
			interfaceName: lastInterface?.name,
			localAddress: lastInterface?.address,
			errorMessage: lastError
		)
	}

	// MARK: - Private

	/// Whether `port` accepts a lo0-bound connection through `interface`,
	/// closing the socket immediately afterwards. Lets callers gate a direct
	/// dial on a port that actually listens instead of waiting out a dead one.
	static func isPortReachable(
		interface: LocalInterface,
		port: UInt16,
		timeout: TimeInterval = 1.0
	) -> Bool {
		guard case .success(let fd) = connect(interface: interface, port: port, timeout: timeout) else {
			return false
		}
		close(fd)
		return true
	}

	/// `::ffff:<ipv4>` sockaddr_in6 for binding or connecting.
	private static func mappedAddress(_ ipv4: String, port: UInt16) -> sockaddr_in6? {
		var address = sockaddr_in6()
		address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
		address.sin6_family = sa_family_t(AF_INET6)
		address.sin6_port = port.bigEndian
		guard inet_pton(AF_INET6, "::ffff:\(ipv4)", &address.sin6_addr) == 1 else { return nil }
		return address
	}

	private static func connect(interface: LocalInterface, port: UInt16, timeout: TimeInterval) -> Result<Int32, DirectLockdownConnectError> {
		guard let destination = mappedAddress(interface.address, port: port),
			  let source = mappedAddress(interface.address, port: 0) else {
			return .failure(DirectLockdownConnectError(message: "Invalid local address"))
		}
		let loIndex = if_nametoindex("lo0")
		guard loIndex != 0 else {
			return .failure(DirectLockdownConnectError(message: "No loopback interface"))
		}

		let fd = socket(AF_INET6, SOCK_STREAM, 0)
		guard fd >= 0 else {
			return .failure(DirectLockdownConnectError(message: String(cString: strerror(errno))))
		}
		func fail(_ message: String) -> Result<Int32, DirectLockdownConnectError> {
			close(fd)
			return .failure(DirectLockdownConnectError(message: message))
		}

		var v6Only: Int32 = 0
		guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
			return fail(String(cString: strerror(errno)))
		}
		var noSigPipe: Int32 = 1
		_ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
		var boundInterface = loIndex
		guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &boundInterface, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
			return fail(String(cString: strerror(errno)))
		}

		var bindAddress = source
		let bindResult = withUnsafePointer(to: &bindAddress) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
			}
		}
		guard bindResult == 0 else {
			return fail(String(cString: strerror(errno)))
		}

		let originalFlags = fcntl(fd, F_GETFL, 0)
		guard originalFlags != -1, fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) != -1 else {
			return fail(String(cString: strerror(errno)))
		}

		var connectAddress = destination
		let connectResult = withUnsafePointer(to: &connectAddress) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
				Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
			}
		}

		if connectResult != 0 {
			let connectErrno = errno
			if connectErrno != EINPROGRESS {
				return fail(String(cString: strerror(connectErrno)))
			}

			var writeSet = fd_set()
			__darwin_fd_set(fd, &writeSet)
			var waitTime = timeval()
			waitTime.tv_sec = Int(timeout)
			waitTime.tv_usec = __darwin_suseconds_t(Int((timeout - Double(waitTime.tv_sec)) * 1_000_000))

			let selectResult = select(fd + 1, nil, &writeSet, nil, &waitTime)
			if selectResult == 0 {
				return fail("Connection timed out")
			} else if selectResult == -1 {
				return fail(String(cString: strerror(errno)))
			}

			var socketError: Int32 = 0
			var length = socklen_t(MemoryLayout<Int32>.size)
			guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
				return fail(String(cString: strerror(errno)))
			}
			if socketError != 0 {
				return fail(String(cString: strerror(socketError)))
			}
		}

		guard fcntl(fd, F_SETFL, originalFlags) != -1 else {
			return fail(String(cString: strerror(errno)))
		}
		return .success(fd)
	}
}
