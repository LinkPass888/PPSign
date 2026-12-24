//
//  JITProgress.swift
//  PPSign
//
//  Progress of a JIT launch: the Developer Disk Image being checked,
//  downloaded and mounted, then the app being launched. Reported from the
//  background JIT thread and shown in the JIT list.
//

import Combine
import Foundation
import NimbleExtensions

/// One step of a JIT launch. While the Developer Disk Image downloads, it
/// also carries which file is being fetched and the overall progress.
enum JITProgressStep: Equatable, Sendable {
	case checkingDeveloperDiskImage
	case downloadingDeveloperDiskImage(file: Int, fileCount: Int, progress: Double)
	case mountingDeveloperDiskImage
	case launchingApp
}

extension JITProgressStep {
	/// The text shown for this step in the JIT list.
	var message: String {
		switch self {
		case .checkingDeveloperDiskImage:
			return String.localized("Checking Developer Disk Image…")
		case let .downloadingDeveloperDiskImage(file, fileCount, progress):
			let percent = Int((progress.clamped(to: 0...1) * 100).rounded(.down))
			return String.localized(
				"Downloading Developer Disk Image (%lld/%lld · %lld%%)…",
				arguments: file, fileCount, percent
			)
		case .mountingDeveloperDiskImage:
			return String.localized("Mounting Developer Disk Image…")
		case .launchingApp:
			return String.localized("Launching app…")
		}
	}

	/// The determinate progress to show for this step, or nil when the step
	/// has no measurable progress and only spins.
	var progress: Double? {
		guard case let .downloadingDeveloperDiskImage(_, _, progress) = self else { return nil }
		return progress.clamped(to: 0...1)
	}
}

/// Holds the current step of the JIT launch for the UI. `report` may be
/// called from any thread.
@MainActor
final class JITProgressModel: ObservableObject {
	@Published private(set) var step: JITProgressStep?

	nonisolated func report(_ step: JITProgressStep) {
		Task { @MainActor in
			self.step = step
		}
	}

	func clear() {
		step = nil
	}
}

private extension Double {
	func clamped(to range: ClosedRange<Double>) -> Double {
		min(max(self, range.lowerBound), range.upperBound)
	}
}
