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
		case certs
	}

	private static let _retryDelay: TimeInterval = 0.1
	private static let _maxRetries = 25

	private var _cancellables = Set<AnyCancellable>()
	private var _started = false
	private var _host: UIHostingController<AnyView>?
	private var _alert: UIAlertController?
	private var _alertRequestID: UUID?
	private var _kind: Kind?
	private var _twoFactor: TwoFactorRequest?
	private var _teams: [TeamChoice]?
	private var _certs: [(serial: String, name: String, machine: String)]?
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
			.combineLatest(engine.$teamChoices, engine.$certChoices)
			.sink { [weak self] request, teams, certs in
				self?._apply(twoFactor: request, teams: teams, certs: certs)
			}
			.store(in: &_cancellables)
	}

	// MARK: - State

	private var _desiredKind: Kind? {
		if _twoFactor != nil { return .twoFactor }
		if _certs != nil { return .certs }
		if _teams != nil { return .team }
		return nil
	}

	private func _apply(twoFactor: TwoFactorRequest?, teams: [TeamChoice]?, certs: [(serial: String, name: String, machine: String)]?) {
		_twoFactor = twoFactor
		_teams = teams
		_certs = certs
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
		if let alert = _alert, !_isPresenting, !_isDismissing, alert.presentingViewController == nil {
			_alert = nil
			_alertRequestID = nil
			_kind = nil
		}

		guard let kind = _desiredKind else {
			if (_host != nil || _alert != nil), !_isDismissing {
				_dismiss()
			}
			return
		}

		if kind == .certs, let certs = _certs {
			if _alert != nil, _kind == .certs { return }
			guard !_isPresenting, !_isDismissing else { return }
			if _host != nil || _alert != nil {
				_dismiss()
				return
			}
			_presentCertAlert(certs)
			return
		}

		// Verification prompt is a system alert, like SideStore.
		if kind == .twoFactor, let request = _twoFactor {
			if _alert != nil, _alertRequestID == request.id { return }
			guard !_isPresenting, !_isDismissing else { return }
			if _host != nil || _alert != nil {
				_dismiss()
				return
			}
			_presentTwoFactorAlert(request)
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

	private func _presentCertAlert(_ certs: [(serial: String, name: String, machine: String)]) {
		guard let presenter = _presenter() else { _scheduleRetry(); return }
		guard !presenter.isBeingDismissed, !presenter.isBeingPresented,
		      presenter.transitionCoordinator == nil, presenter.presentedViewController == nil
		else { _scheduleRetry(); return }
		let engine = RustEngine.shared
		let alert = UIAlertController(
			title: .localized("Certificate Limit Reached"),
			message: .localized("Choose a certificate to revoke so a new one can be created."),
			preferredStyle: .alert
		)
		alert.overrideUserInterfaceStyle = presenter.view.window?.overrideUserInterfaceStyle ?? .unspecified
		for cert in certs {
			let title = [cert.name, cert.machine].filter { !$0.isEmpty }.joined(separator: " · ")
			alert.addAction(UIAlertAction(title: title.isEmpty ? cert.serial : title, style: .destructive) { _ in
				engine.answerCert(cert.serial)
			})
		}
		alert.addAction(UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in
			engine.answerCert(nil)
		})
		_alert = alert
		_kind = .certs
		_isPresenting = true
		presenter.present(alert, animated: true) { [weak self] in
			MainActor.assumeIsolated {
				guard let self else { return }
				self._isPresenting = false
				self._reconcile()
			}
		}
	}

	private func _presentTwoFactorAlert(_ request: TwoFactorRequest) {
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
		let engine = RustEngine.shared
		let message: String
		switch request.method {
		case "sms": message = .localized("Enter the code sent by text message.")
		case "voice": message = .localized("Enter the code from the phone call.")
		case "choose": message = .localized("Choose how to receive a verification code.")
		default: message = .localized("Enter the code shown on your trusted devices.")
		}
		let alert = UIAlertController(
			title: .localized("Two-Factor Authentication"),
			message: [message, request.lastError].compactMap { $0 }.joined(separator: "\n"),
			preferredStyle: .alert
		)
		alert.overrideUserInterfaceStyle = presenter.view.window?.overrideUserInterfaceStyle ?? .unspecified
		if request.method != "choose" {
			alert.addTextField { field in
				field.placeholder = .localized("Verification Code")
				field.keyboardType = .numberPad
				field.textContentType = .oneTimeCode
			}
			alert.addAction(UIAlertAction(title: .localized("Verify"), style: .default) { _ in
				let code = (alert.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
				engine.answerTwoFactor(code: code)
			})
		}
		for number in request.numbers {
			alert.addAction(UIAlertAction(title: "\(number.number) (\(number.pushMode))", style: .default) { _ in
				engine.answerTwoFactor(action: number.pushMode, numberID: number.id)
			})
		}
		if !request.numbers.isEmpty {
			alert.addAction(UIAlertAction(title: .localized("Trusted Devices"), style: .default) { _ in
				engine.answerTwoFactor(action: "devices")
			})
		}
		alert.addAction(UIAlertAction(title: .localized("Cancel"), style: .cancel) { _ in
			engine.cancelPrompts()
		})
		_alert = alert
		_alertRequestID = request.id
		_kind = .twoFactor
		_isPresenting = true
		presenter.present(alert, animated: true) { [weak self] in
			MainActor.assumeIsolated {
				guard let self else { return }
				self._isPresenting = false
				self._reconcile()
			}
		}
	}

	private func _dismiss() {
		if let alert = _alert {
			guard !_isDismissing else { return }
			_isDismissing = true
			_alert = nil
			_alertRequestID = nil
			_kind = nil
			alert.dismiss(animated: true) { [weak self] in
				MainActor.assumeIsolated {
					self?._isDismissing = false
					self?._reconcile()
				}
			}
			return
		}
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
		case .certs:
			inner = AnyView(EmptyView())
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
		case .certificate:
			if _certs != nil { RustEngine.shared.answerCert(nil) }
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
