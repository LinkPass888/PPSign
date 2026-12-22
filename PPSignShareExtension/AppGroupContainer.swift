//
//  AppGroupContainer.swift
//  PPSignShareExtension
//
//  Resolves an App Group container that is actually usable at runtime, instead
//  of assuming `group.com.linkpass.ppsign` is signed into every build.
//

import Foundation
import Darwin

enum AppGroupContainer {
	static let fallbackIdentifier = "group.com.linkpass.ppsign"

	/// Candidate App Group identifiers, highest priority first:
	/// 1. `com.apple.security.application-groups` from this process's embedded
	///    provisioning profile (the groups the build is really signed for)
	/// 2. the historical `group.com.linkpass.ppsign`
	/// 3. `group.<mainBundleID>` derived from our bundle identifier
	static func candidateIdentifiers() -> [String] {
		var candidates: [String] = []
		// The groups this process was actually signed with, read from our
		// own entitlements. An extension has no embedded profile to read,
		// so this is the only source that reflects the real signature.
		if let groups = ownEntitlementAppGroups() {
			candidates.append(contentsOf: groups)
		}
		if let groups = embeddedProvisioningProfileAppGroups() {
			candidates.append(contentsOf: groups)
		}
		candidates.append(fallbackIdentifier)
		if let derived = derivedIdentifier() {
			candidates.append(derived)
		}

		var seen = Set<String>()
		return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
	}

	/// Returns the first candidate that resolves to a writable container.
	static func find() -> (identifier: String, url: URL)? {
		let fm = FileManager.default
		for identifier in candidateIdentifiers() {
			guard let url = fm.containerURL(
				forSecurityApplicationGroupIdentifier: identifier
			), isWritableContainer(url) else { continue }
			return (identifier, url)
		}
		return nil
	}

	/// Short diagnostic for the main app's log when no group is usable:
	/// which candidates were tried and whether each resolved at all.
	static func failureDiagnostic() -> String {
		let fm = FileManager.default
		return candidateIdentifiers().map { identifier in
			if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
				return "\(identifier)=unwritable(\(url.path))"
			}
			return "\(identifier)=nil"
		}.joined(separator: ", ")
	}

	/// Resolves a specific group (passed by the Share Extension) when possible,
	/// otherwise falls back to dynamic detection.
	static func containerURL(preferring identifier: String? = nil) -> URL? {
		let fm = FileManager.default
		if let identifier, !identifier.isEmpty,
		   let url = fm.containerURL(forSecurityApplicationGroupIdentifier: identifier),
		   isWritableContainer(url) {
			return url
		}
		return find()?.url
	}

	/// `containerURL(forSecurityApplicationGroupIdentifier:)` can hand back a
	/// URL even when the container is not actually reachable (e.g. a group
	/// listed in an embedded profile but stripped by re-signing), so probe a
	/// real write before trusting it.
	private static func isWritableContainer(_ url: URL) -> Bool {
		let fm = FileManager.default
		var isDirectory: ObjCBool = false
		guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory),
		      isDirectory.boolValue else { return false }
		let probe = url.appendingPathComponent(".ppsign-write-probe-\(UUID().uuidString)")
		do {
			try fm.createDirectory(at: probe, withIntermediateDirectories: false)
			try? fm.removeItem(at: probe)
			return true
		} catch {
			return false
		}
	}

	private static func derivedIdentifier() -> String? {
		guard var bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
		// Extension bundle IDs look like `<host>.ShareExtension`; the App Group
		// belongs to the host app, so drop the extension suffix before deriving.
		let extensionSuffix = ".ShareExtension"
		if bundleID.hasSuffix(extensionSuffix) {
			bundleID = String(bundleID.dropLast(extensionSuffix.count))
		}
		return "group." + bundleID
	}

	/// `com.apple.security.application-groups` from this process's own
	/// signed entitlements. SecTask is private on iOS, so resolve it from
	/// the Security framework at runtime.
	private static func ownEntitlementAppGroups() -> [String]? {
		typealias CreateFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
		typealias CopyFn = @convention(c) (UnsafeMutableRawPointer, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?
		guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW),
		      let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
		      let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement")
		else { return nil }
		let create = unsafeBitCast(createSym, to: CreateFn.self)
		let copy = unsafeBitCast(copySym, to: CopyFn.self)
		guard let task = create(nil) else { return nil }
		defer { Unmanaged<AnyObject>.fromOpaque(task).release() }
		guard let value = copy(task, "com.apple.security.application-groups" as CFString, nil) else { return nil }
		return value as? [String]
	}

	/// Extracts `Entitlements["com.apple.security.application-groups"]` from the
	/// embedded CMS-signed provisioning profile (its XML plist sits between
	/// `<?xml` and `</plist>`).
	private static func embeddedProvisioningProfileAppGroups() -> [String]? {
		guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
		      let data = try? Data(contentsOf: url),
		      let xmlStart = data.range(of: Data("<?xml".utf8)),
		      let xmlEnd = data.range(
		          of: Data("</plist>".utf8),
		          options: [],
		          in: xmlStart.lowerBound..<data.endIndex
		      )
		else { return nil }

		let xmlData = Data(data[xmlStart.lowerBound..<xmlEnd.upperBound])
		guard let object = try? PropertyListSerialization.propertyList(
		          from: xmlData,
		          options: [],
		          format: nil
		      ),
		      let plist = object as? [String: Any],
		      let entitlements = plist["Entitlements"] as? [String: Any],
		      let groups = entitlements["com.apple.security.application-groups"] as? [String]
		else { return nil }
		return groups
	}
}
