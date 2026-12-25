//
//  DestructiveConfirm.swift
//  PPSign
//
//  Created by Ryuk
//

import UIKit
import NimbleExtensions

enum DestructiveConfirm {
	static func present(
		title: String,
		message: String = "",
		confirmTitle: String = .localized("Proceed"),
		destructive: Bool = true,
		warning: String = .localized("This action cannot be undone. Would you like to proceed?"),
		alternativeTitle: String? = nil,
		alternative: (() -> Void)? = nil,
		confirm: @escaping () -> Void
	) {
		let proceed = UIAlertAction(
			title: confirmTitle,
			style: destructive ? .destructive : .default
		) { _ in
			confirm()
		}

		var body = ""
		if !message.isEmpty { body = message }
		if !warning.isEmpty {
			if !body.isEmpty { body += "\n" }
			body.append(warning)
		}

		var actions: [UIAlertAction] = []
		if let alternativeTitle, let alternative {
			actions.append(UIAlertAction(title: alternativeTitle, style: .default) { _ in
				alternative()
			})
		}
		actions.append(proceed)

		UIAlertController.showAlertWithCancel(
			title: title,
			message: body.isEmpty ? nil : body,
			style: UIDevice.current.userInterfaceIdiom == .pad ? .alert : .actionSheet,
			actions: actions
		)
	}
}
