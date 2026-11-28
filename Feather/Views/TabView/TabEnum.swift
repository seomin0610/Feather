//
//  TabEnum.swift
//  feather
//
//  Created by samara on 22.03.2025.
//

import SwiftUI
import NimbleViews

enum TabEnum: String, CaseIterable, Hashable {
	case sources
	case library
	case settings
	case certificates
	case appStore
	
	var title: String {
		switch self {
		case .sources:     	return .localized("Sources")
		case .library: 		return .localized("Library")
		case .settings: 	return .localized("Settings")
		case .certificates:	return .localized("Certificates")
		case .appStore:		return .localized("App Store")
		}
	}
	
	var icon: String {
		switch self {
		case .sources: 		return "globe.desk"
		case .library: 		return "square.grid.2x2"
		case .settings: 	return "gearshape.2"
		case .certificates: return "person.text.rectangle"
		case .appStore: 	return "arrow.down.app"
		}
	}
	
	@ViewBuilder
	static func view(for tab: TabEnum) -> some View {
		switch tab {
		case .sources: SourcesView()
		case .library: LibraryView()
		case .settings: SettingsView()
		case .certificates: NBNavigationView(.localized("Certificates")) { CertificatesView() }
		case .appStore: NavigationStack { StoreAccessView() }
		}
	}
	
	static var defaultTabs: [TabEnum] {
		return [
			.sources,
			.library,
			.settings
		]
	}
	
	var isRemovable: Bool {
		self != .settings
	}

	var isAvailable: Bool {
		#if targetEnvironment(macCatalyst)
		self != .appStore
		#else
		true
		#endif
	}
	
	static let maxTabCount = 5
	
	static let tabBarStorageKey = "Feather.tabBarTabs"
	
	static func tabs(from raw: String) -> [TabEnum] {
		guard !raw.isEmpty else { return defaultTabs }
		var tabs: [TabEnum] = []
		for tab in raw.split(separator: ",").compactMap({ TabEnum(rawValue: String($0)) }) where tab.isAvailable && !tabs.contains(tab) {
			tabs.append(tab)
		}
		if !tabs.contains(.settings) {
			tabs.append(.settings)
		}
		return Array(tabs.prefix(maxTabCount))
	}
	
	static let startTabStorageKey = "Feather.startTab"
	
	static func startTab(from raw: String, in tabs: [TabEnum]) -> TabEnum {
		if let tab = TabEnum(rawValue: raw), tabs.contains(tab) {
			return tab
		}
		return tabs.first ?? .settings
	}
	
	static func storageValue(for tabs: [TabEnum]) -> String {
		tabs.map(\.rawValue).joined(separator: ",")
	}
	
	static var customizableTabs: [TabEnum] {
		return [
			.certificates,
			.appStore
		].filter(\.isAvailable)
	}
}
