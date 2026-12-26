import UIKit

/// The loopback address of this device, as in SideInstaller's Advanced
/// settings. Editable in Settings → Installation (idevice); pairing, heartbeat, and
/// loopback detection all read it from here.
enum DeviceIPSettings {
	static let key = "PPSign.deviceIP"
	static let defaultAddress = "10.7.0.1"

	static var current: String {
		let saved = UserDefaults.standard.string(forKey: key)?
			.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
		return isValidIPv4(saved) ? saved : defaultAddress
	}

	static func isValidIPv4(_ value: String) -> Bool {
		var addr = in_addr()
		return inet_pton(AF_INET, value, &addr) == 1
	}
}

enum LoopbackVPN {
	static let autoConnectKey = "Feather.autoConnectLoopbackVPN"
	static let mobileDataFallbackKey = "PPSign.serverOnMobileData"
	static let appStoreURL = "https://apps.apple.com/us/app/localdevvpn/id6755608044"

	static var mobileDataMessage: String {
		.localized("Join Wi-Fi, turn on Personal Hotspot, or use Server.")
	}

	/// Whether IDevice installs blocked on cellular automatically switch to Server
	static var usesServerOnMobileData: Bool {
		UserDefaults.standard.object(forKey: mobileDataFallbackKey) as? Bool ?? true
	}

	/// iOS blocks IDevice installs on cellular, and direct lockdown needs a local network address
	static func isBlockedOnMobileData() async -> Bool {
		await Task.detached(priority: .utility) {
			NetworkInterfaces.localAddress == nil
		}.value
	}

	static var isAutoConnectEnabled: Bool {
		UserDefaults.standard.object(forKey: autoConnectKey) as? Bool ?? true
	}

	@MainActor
	static var isAppInstalled: Bool {
		URL(string: "localdevvpn://").map(UIApplication.shared.canOpenURL) ?? false
	}

	@MainActor
	static func connect() {
		UIApplication.open("localdevvpn://enable?scheme=ppsign")
	}

	/// Whether the loopback route reaches the device address right now.
	/// Probes the device address itself: a router loopback has no tunnel
	/// interface on this device, and a tunnel interface alone doesn't mean
	/// the address answers. Blocking; call off the main thread.
	static var isConnected: Bool {
		HeartbeatManager.shared.checkSocketConnection(timeoutInSeconds: 1).isConnected
	}

	/// Opens LocalDevVPN when the device address isn't reachable and waits for
	/// it to come up.
	static func ensureConnected(timeout: TimeInterval = 60) async -> Bool {
		if await _checkConnection() { return true }
		guard await isAppInstalled else { return false }

		await connect()

		let deadline = Date().addingTimeInterval(timeout)
		while Date() < deadline, !Task.isCancelled {
			try? await Task.sleep(nanoseconds: 500_000_000)
			guard await _checkConnection() else { continue }
			let heartbeat = HeartbeatManager.shared
			if !heartbeat.isRsd {
				// The TCP provider is rebuilt on the heartbeat thread, give it a beat before installing.
				heartbeat.start(true)
				try? await Task.sleep(nanoseconds: 1_000_000_000)
			}
			return true
		}
		return false
	}

	/// Socket probe off the main thread, for async callers.
	private static func _checkConnection() async -> Bool {
		await Task.detached(priority: .utility) { isConnected }.value
	}

}
