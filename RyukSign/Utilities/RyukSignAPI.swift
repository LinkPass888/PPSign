//
//  RyukSignAPI.swift
//  RyukSign
//
//  RyukSign configuration and constants
//

import Foundation
import Security

enum RyukSignAPI {
	// MARK: - Repos

	static let reposListURL = URL(string: "https://raw.githubusercontent.com/faroukbmiled/RyukSign/refs/heads/main/repos.json")!

	// MARK: - Excluded Sources

	private static let excludedSourcesKey = "RyukSign.excludedSourceIdentifiers"

	/// Set of source identifiers excluded from "All Repositories"
	static var excludedSourceIdentifiers: Set<String> {
		get {
			let array = UserDefaults.standard.stringArray(forKey: excludedSourcesKey) ?? []
			return Set(array)
		}
		set {
			UserDefaults.standard.set(Array(newValue), forKey: excludedSourcesKey)
		}
	}

	static func isSourceExcluded(_ identifier: String) -> Bool {
		excludedSourceIdentifiers.contains(identifier)
	}

	static func setSourceExcluded(_ identifier: String, excluded: Bool) {
		var ids = excludedSourceIdentifiers
		if excluded {
			ids.insert(identifier)
		} else {
			ids.remove(identifier)
		}
		excludedSourceIdentifiers = ids
	}
}
