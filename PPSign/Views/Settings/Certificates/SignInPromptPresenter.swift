//
//  SignInPromptPresenter.swift
//  PPSign
//
//  Top-level 2FA / team prompt presenter. Presented from the topmost UIKit
//  controller instead of a SwiftUI `.sheet` on the root view, so prompts can
//  appear over a `fullScreenCover` (e.g. SigningView) without a modal conflict.
//

import SwiftUI
import UIKit
import Combine
import NimbleExtensions

@MainActor
final class SignInPromptPresenter: NSObject, UIAdaptivePresentationControllerDelegate {
	static let shared = SignInPromptPresenter()

	private enum Kind {
		case twoFactor
		case team
	}

	private static let _retryDelay: TimeInterval = 0.1
	private static let _maxRetries = 25

	private var _cancellables = Set<AnyCancellable>()
	private var _started = false
	private var _host: UIHostingController<AnyView>?
	private var _kind: Kind?
	private var _twoFactor: TwoFactorRequest?
	private var _teams: [TeamChoice]?
	private var _isPresenting = false
	private var _isDismissing = false
	private var _retryGeneration = 0
	private var _retryCount = 0

	private override init() {
		super.init()
	}

	/// Starts observing the engine's prompts. Safe to call more than once.
	func start() {
		guard !_started else { return }
		_started = true

		let engine = RustEngine.shared
		engine.$twoFactorRequest
			.combineLatest(engine.$teamChoices)
			.sink { [weak self] request, teams in
				self?._apply(twoFactor: request, teams: teams)
			}
			.store(in: &_cancellables)
	}

	// MARK: - State

	private var _desiredKind: Kind? {
		if _twoFactor != nil { return .twoFactor }
		if _teams != nil { return .team }
		return nil
	}

	private func _apply(twoFactor: TwoFactorRequest?, teams: [TeamChoice]?) {
		_twoFactor = twoFactor
		_teams = teams
		_retryCount = 0
		_reconcile()
	}

	private func _reconcile() {
		// Any pending retry is superseded by this pass.
		_retryGeneration += 1

		// Drop a host that UIKit already removed from the hierarchy.
		if let host = _host, !_isPresenting, !_isDismissing, host.presentingViewController == nil {
			_host = nil
			_kind = nil
		}

		guard let kind = _desiredKind else {
			if _host != nil, !_isDismissing {
				_dismiss()
			}
			return
		}

		if let host = _host, _kind == kind {
			// Same prompt still on screen: refresh its content in place so an
			// updated request (next 2FA step, retry with lastError, new team
			// list) replaces what is shown without dismissing the sheet.
			guard !_isDismissing else { return }
			host.rootView = _content(for: kind)
			return
		}

		// An in-flight transition re-runs _reconcile() when it completes.
		guard !_isPresenting, !_isDismissing else { return }

		if _host != nil {
			// A different prompt is showing: dismiss it, then present the new one.
			_dismiss()
			return
		}

		_present(kind)
	}

	// MARK: - Present / dismiss

	private func _presenter() -> UIViewController? {
		var top = UIApplication.topViewController()
		if top == nil {
			top = UIApplication.shared.connectedScenes
				.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
				.first
		}
		while let presented = top?.presentedViewController {
			top = presented
		}
		return top
	}

	private func _present(_ kind: Kind) {
		guard let presenter = _presenter() else {
			_scheduleRetry()
			return
		}
		guard !presenter.isBeingDismissed, !presenter.isBeingPresented,
		      presenter.transitionCoordinator == nil, presenter.presentedViewController == nil
		else {
			_scheduleRetry()
			return
		}

		let host = UIHostingController(rootView: _content(for: kind))
		host.isModalInPresentation = true
		host.overrideUserInterfaceStyle = presenter.view.window?.overrideUserInterfaceStyle ?? .unspecified
		// SideStore-style: centered alert, not a bottom sheet.
		host.modalPresentationStyle = .overFullScreen
		host.modalTransitionStyle = .crossDissolve
		host.view.backgroundColor = .clear
		host.presentationController?.delegate = self

		_host = host
		_kind = kind
		_isPresenting = true

		presenter.present(host, animated: true) { [weak self] in
			MainActor.assumeIsolated {
				guard let self else { return }
				self._isPresenting = false
				self._reconcile()
			}
		}

		// UIKit drops a presentation when another transition starts in the same
		// turn and its completion never fires; recover instead of getting stuck.
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
			MainActor.assumeIsolated {
				guard let self, self._isPresenting, self._host === host else { return }
				self._isPresenting = false
				if host.presentingViewController == nil {
					self._host = nil
					self._kind = nil
				}
				self._reconcile()
			}
		}
	}

	private func _dismiss() {
		guard let host = _host, !_isDismissing else { return }
		_isDismissing = true

		let finish: () -> Void = { [weak self, weak host] in
			MainActor.assumeIsolated {
				guard let self else { return }
				self._isDismissing = false
				if self._host === host {
					self._host = nil
					self._kind = nil
				}
				self._reconcile()
			}
		}

		if host.presentingViewController != nil {
			host.dismiss(animated: true, completion: finish)
		} else {
			finish()
		}
	}

	private func _scheduleRetry() {
		guard _retryCount < Self._maxRetries else { return }
		_retryCount += 1
		let generation = _retryGeneration
		DispatchQueue.main.asyncAfter(deadline: .now() + Self._retryDelay) { [weak self] in
			MainActor.assumeIsolated {
				guard let self, self._retryGeneration == generation else { return }
				self._reconcile()
			}
		}
	}

	// MARK: - Content

	private func _content(for kind: Kind) -> AnyView {
		let inner: AnyView
		switch kind {
		case .twoFactor:
			if let request = _twoFactor {
				inner = AnyView(TwoFactorPromptView(request: request).id(request.id))
			} else {
				inner = AnyView(EmptyView())
			}
		case .team:
			inner = AnyView(TeamPromptView(choices: _teams ?? []))
		}
		return AnyView(
			ZStack {
				Color.black.opacity(0.35)
					.ignoresSafeArea()
				inner
					.frame(maxWidth: 340)
					.frame(height: 420)
					.clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
					.shadow(color: .black.opacity(0.25), radius: 24, y: 8)
					.padding(.horizontal, 24)
			}
		)
	}

	// MARK: - UIAdaptivePresentationControllerDelegate

	func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
		guard let host = _host, !_isDismissing, presentationController.presentedViewController === host else { return }
		_host = nil
		let kind = _kind
		_kind = nil
		// A dismissed prompt must still release the waiting Rust callback so
		// sign-in never hangs on the semaphore.
		switch kind {
		case .twoFactor:
			if _twoFactor != nil { RustEngine.shared.cancelPrompts() }
		case .team:
			if _teams != nil { RustEngine.shared.answerTeam(nil) }
		case nil:
			break
		}
	}
}

// MARK: - Two-factor prompt

private struct TwoFactorPromptView: View {
	@ObservedObject private var _engine = RustEngine.shared
	let request: TwoFactorRequest
	@State private var _code = ""

	var body: some View {
		NavigationStack {
			Form {
				Section {
					Text(_prompt)
						.font(.subheadline)
					if let lastError = request.lastError {
						Text(lastError)
							.font(.footnote)
							.foregroundStyle(.red)
					}
					TextField(.localized("Verification Code"), text: $_code)
						.keyboardType(.numberPad)
						.textContentType(.oneTimeCode)
				}
				if !request.numbers.isEmpty {
					Section(.localized("Send Code To")) {
						ForEach(request.numbers, id: \.id) { number in
							Button("\(number.number) (\(number.pushMode))") {
								_engine.answerTwoFactor(action: number.pushMode, numberID: number.id)
							}
						}
						Button(.localized("Trusted Devices")) {
							_engine.answerTwoFactor(action: "devices")
						}
					}
				}
			}
			.navigationTitle(.localized("Two-Factor Authentication"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _engine.cancelPrompts() }
				}
				ToolbarItem(placement: .confirmationAction) {
					Button(.localized("Verify")) {
						let code = _code.trimmingCharacters(in: .whitespaces)
						_code = ""
						_engine.answerTwoFactor(code: code)
					}
					.appToolbarAction()
					.disabled(_code.trimmingCharacters(in: .whitespaces).isEmpty)
				}
			}
		}
	}

	private var _prompt: String {
		switch request.method {
		case "sms": return .localized("Enter the code sent by text message.")
		case "voice": return .localized("Enter the code from the phone call.")
		case "choose": return .localized("Choose how to receive a verification code.")
		default: return .localized("Enter the code shown on your trusted devices.")
		}
	}
}

// MARK: - Team prompt

private struct TeamPromptView: View {
	@ObservedObject private var _engine = RustEngine.shared
	let choices: [TeamChoice]

	var body: some View {
		NavigationStack {
			List(choices) { team in
				Button {
					_engine.answerTeam(team.teamID)
				} label: {
					HStack {
						VStack(alignment: .leading, spacing: 2) {
							Text(team.name.isEmpty ? team.teamID : team.name)
								.font(.body.weight(.semibold))
							Text("\(team.teamID) · \(team.kind)")
								.font(.footnote)
								.foregroundStyle(.secondary)
						}
						Spacer()
						Image(systemName: "chevron.right")
							.foregroundStyle(.secondary)
					}
				}
			}
			.navigationTitle(.localized("Choose Team"))
			.navigationBarTitleDisplayMode(.inline)
			.toolbar {
				ToolbarItem(placement: .cancellationAction) {
					Button(.localized("Cancel")) { _engine.answerTeam(nil) }
				}
			}
		}
	}
}
