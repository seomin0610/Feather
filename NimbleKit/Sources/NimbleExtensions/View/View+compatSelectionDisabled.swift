//
//  View+compatSelectionDisabled.swift
//  NimbleKit
//

import SwiftUI

extension View {
	@ViewBuilder
	public func compatSelectionDisabled(_ isDisabled: Bool) -> some View {
		if #available(iOS 17.0, *) {
			self.selectionDisabled(isDisabled)
		} else {
			self
		}
	}
}
