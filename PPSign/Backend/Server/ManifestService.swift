//
//  ManifestService.swift
//  PPSign
//
//  Created by Ryuk
//

import Foundation
import OSLog

// itms-services:// only accepts a manifest from a publicly trusted host
enum ManifestService {
	private static let endpoints = [
		"https://ryuksign-install.ryuksign.workers.dev/genPlist",
		"https://api.palera.in/genPlist",
	]
	
	static func resolve(for app: AppInfoPresentable, payload: URL) async -> URL? {
		let candidates = endpoints.compactMap { _url(endpoint: $0, app: app, payload: payload) }
		guard !candidates.isEmpty else { return nil }

		// Probe every endpoint concurrently instead of waiting on each in turn.
		return await withTaskGroup(of: (Int, Bool).self) { group in
			for (index, candidate) in candidates.enumerated() {
				group.addTask {
					(index, await _serves(candidate))
				}
			}

			var results: [Bool?] = Array(repeating: nil, count: candidates.count)
			while let (index, ok) = await group.next() {
				results[index] = ok
				if ok, (0..<index).allSatisfy({ results[$0] == .some(false) }) {
					// Every earlier endpoint already failed: this is the best answer.
					group.cancelAll()
					return candidates[index]
				}
				if !ok {
					Logger.misc.error("Manifest endpoint unusable: \(candidates[index].host ?? "?", privacy: .public)")
				}
			}

			if let index = results.firstIndex(of: .some(true)) {
				return candidates[index]
			}
			return candidates.first
		}
	}
	
	private static func _url(endpoint: String, app: AppInfoPresentable, payload: URL) -> URL? {
		guard
			var comps = URLComponents(string: endpoint),
			let identifier = app.identifier,
			let name = app.name,
			let version = app.version
		else {
			return nil
		}
		
		comps.setQuery([
			URLQueryItem(name: "bundleid", value: identifier),
			URLQueryItem(name: "name", value: name),
			URLQueryItem(name: "version", value: version),
			URLQueryItem(name: "fetchurl", value: payload.absoluteString),
		])
		
		return comps.url
	}
	
	private static func _serves(_ url: URL) async -> Bool {
		guard
			let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10)),
			(response as? HTTPURLResponse)?.statusCode == 200
		else {
			return false
		}
		
		return data.starts(with: Array("<?xml".utf8))
	}
}

extension URLComponents {
	// URLQueryItem leaves + alone, servers read that as a space (app names like "C++")
	mutating func setQuery(_ items: [URLQueryItem]) {
		queryItems = items
		percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
	}
}
