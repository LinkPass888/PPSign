//
//  PairingLiveActivity.swift
//  PPSign
//
//  Drives the pairing Live Activity, modeled on SideInstaller by
//  FrizzleM: up while pairing, showing the PIN once Settings asks for
//  it, so the code can be read without leaving Settings.
//

import ActivityKit
import UIKit

@available(iOS 16.2, *)
@MainActor
final class PairingLiveActivity {
	static let shared = PairingLiveActivity()

	private typealias PairingActivity = Activity<PairingActivityAttributes>
	private typealias ContentState = PairingActivityAttributes.ContentState

	private var _activity: PairingActivity?
	private var _queue: Task<Void, Never>?
	private var _hold: Task<Void, Never>?

	private init() {
		NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
		) { [weak self] _ in
			MainActor.assumeIsolated { self?._hold?.cancel() }
		}
	}

	func start() {
		guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
		_enqueue { [self] in
			await _endAll()
			_activity = try? PairingActivity.request(
				attributes: PairingActivityAttributes(),
				content: Self._content(.waiting)
			)
		}
	}

	func show(code: String) {
		_enqueue { [self] in
			guard let _activity else { return }
			let content = Self._content(.code(code))
			await _activity.update(content, alertConfiguration: Self._alert(for: content))
		}
	}

	func waiting() {
		_enqueue { [self] in
			guard let _activity else { return }
			await _activity.update(Self._content(.waiting), alertConfiguration: nil)
		}
	}

	func finish(paired: Bool) {
		_enqueue { [self] in
			guard let _activity else { return }
			self._activity = nil
			let app = UIApplication.shared
			if paired, app.applicationState != .active {
				let wait = Task { _ = try? await Task.sleep(for: .seconds(15)) }
				_hold = wait
				let background = app.beginBackgroundTask { wait.cancel() }
				let content = Self._content(.paired)
				await _activity.update(content, alertConfiguration: Self._alert(for: content))
				await wait.value
				_hold = nil
				await _activity.end(nil, dismissalPolicy: .immediate)
				app.endBackgroundTask(background)
			} else {
				await _activity.end(nil, dismissalPolicy: .immediate)
			}
		}
	}

	private func _enqueue(_ operation: @escaping @MainActor () async -> Void) {
		let previous = _queue
		_queue = Task {
			await previous?.value
			await operation()
		}
	}

	private func _endAll() async {
		_activity = nil
		for leftover in PairingActivity.activities {
			await leftover.end(nil, dismissalPolicy: .immediate)
		}
	}

	private static func _content(_ stage: ContentState.Stage) -> ActivityContent<ContentState> {
		let title: String
		let detail: String
		switch stage {
		case .waiting:
			title = .localized("Pair in Settings")
			detail = .localized("Privacy & Security › Developer Mode › Pair with PPSign")
		case .code:
			title = .localized("Pairing PIN")
			detail = .localized("Type this into the prompt in Settings.")
		case .paired:
			title = .localized("Paired")
			detail = .localized("Tap to return to PPSign.")
		}
		return ActivityContent(
			state: ContentState(stage: stage, title: title, detail: detail),
			staleDate: nil
		)
	}

	private static func _alert(for content: ActivityContent<ContentState>) -> AlertConfiguration {
		AlertConfiguration(
			title: LocalizedStringResource(String.LocalizationValue(content.state.title)),
			body: LocalizedStringResource(String.LocalizationValue(content.state.detail)),
			sound: .default
		)
	}
}
