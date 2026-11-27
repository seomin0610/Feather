//
//  VariedTabbarView.swift
//  Feather
//
//  Created by samara on 11.04.2025.
//

import SwiftUI

struct VariedTabbarView: View {
	@AppStorage("Feather.useFilledSymbols")
	private var _useFilledSymbols: Bool = true
	
	init() {}
	
	var body: some View {
		Group {
			if #available(iOS 18, *) {
				ExtendedTabbarView()
			} else {
				TabbarView()
			}
		}
		.symbolVariant(_useFilledSymbols ? .fill : .none)
	}
}
