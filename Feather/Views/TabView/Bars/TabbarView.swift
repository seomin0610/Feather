//
//  TabbarView.swift
//  feather
//
//  Created by samara on 23.03.2025.
//

import SwiftUI

struct TabbarView: View {
	@Environment(\.scenePhase) private var _scenePhase
	@State private var selectedTab: TabEnum
	@StateObject private var updateManager = UpdateManager.shared
	@AppStorage(UpdateManager.showAvailableUpdatesKey) private var _showAvailableUpdates: Bool = true

	@AppStorage("Feather.useFilledSymbols") private var _useFilledSymbols: Bool = true
	@AppStorage(TabEnum.tabBarStorageKey) private var _tabBarTabs: String = ""
	
	private var _tabs: [TabEnum] { TabEnum.tabs(from: _tabBarTabs) }

	init() {
		let defaults = UserDefaults.standard
		let tabs = TabEnum.tabs(from: defaults.string(forKey: TabEnum.tabBarStorageKey) ?? "")
		let startTab = defaults.string(forKey: TabEnum.startTabStorageKey) ?? ""
		_selectedTab = State(initialValue: TabEnum.startTab(from: startTab, in: tabs))
	}

	var body: some View {
		TabView(selection: $selectedTab) {
			ForEach(_tabs, id: \.self) { tab in
				TabEnum.view(for: tab)
					.tabItem {
						Label(tab.title, systemImage: tab.icon)
							.environment(\.symbolVariants, _useFilledSymbols ? .fill : .none)
					}
					.tag(tab)
					.badge(tab == .library ? updateManager.updateCount(showingAppUpdates: _showAvailableUpdates) : 0)
			}
		}
		.onAppear(perform: _keepSelectionVisible)
		.onChange(of: _tabBarTabs) { _ in _keepSelectionVisible() }
		.task {
			await updateManager.checkForUpdatesIfNeeded()
		}
		.onChange(of: _scenePhase) { phase in
			guard phase == .active else { return }
			Task { await updateManager.checkForUpdatesIfNeeded() }
		}
	}
	
	private func _keepSelectionVisible() {
		if !_tabs.contains(selectedTab), let first = _tabs.first {
			selectedTab = first
		}
	}
}
