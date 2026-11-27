//
//  TabbarController.swift
//  feather
//
//  Created by samara on 5/17/24.
//  Copyright (c) 2024 Samara M (khcrysalis)
//

import SwiftUI
import NukeUI
import CoreData

@available(iOS 18, *)
struct ExtendedTabbarView: View {
	private enum Selection: Hashable {
		case tab(TabEnum)
		case allSources
		case source(NSManagedObjectID)
	}
	
	@Environment(\.horizontalSizeClass) var horizontalSizeClass
	@Environment(\.scenePhase) private var _scenePhase
	@AppStorage("Feather.tabCustomization") var customization = TabViewCustomization()
	@StateObject var viewModel = SourcesViewModel.shared
	@StateObject private var updateManager = UpdateManager.shared
	@AppStorage(UpdateManager.showAvailableUpdatesKey) private var _showAvailableUpdates: Bool = true

	@AppStorage("Feather.useFilledSymbols") private var _useFilledSymbols: Bool = true
	@AppStorage(TabEnum.tabBarStorageKey) private var _tabBarTabs: String = ""
	
	private var _tabs: [TabEnum] { TabEnum.tabs(from: _tabBarTabs) }
	private var _hiddenTabs: [TabEnum] { TabEnum.allCases.filter { !_tabs.contains($0) } }

	@State private var _selection: Selection
	@State private var _isAddingPresenting = false
	
	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
		animation: .snappy
	) private var _sources: FetchedResults<AltSource>
		
	init() {
		let defaults = UserDefaults.standard
		let tabs = TabEnum.tabs(from: defaults.string(forKey: TabEnum.tabBarStorageKey) ?? "")
		let startTab = defaults.string(forKey: TabEnum.startTabStorageKey) ?? ""
		__selection = State(initialValue: .tab(TabEnum.startTab(from: startTab, in: tabs)))
	}
	
	var body: some View {
		TabView(selection: $_selection) {
			ForEach(_tabs, id: \.self) { tab in
				Tab(value: Selection.tab(tab)) {
					TabEnum.view(for: tab)
				} label: {
					_tabLabel(tab.title, systemImage: tab.icon)
				}
				.badge(tab == .library ? updateManager.updateCount(showingAppUpdates: _showAvailableUpdates) : 0)
			}

			ForEach(_hiddenTabs, id: \.self) { tab in
				Tab(value: Selection.tab(tab)) {
					TabEnum.view(for: tab)
				} label: {
					_tabLabel(tab.title, systemImage: tab.icon)
				}
				.customizationID("tab.\(tab.rawValue)")
				.defaultVisibility(.hidden, for: .tabBar)
				.customizationBehavior(.reorderable, for: .tabBar, .sidebar)
				.hidden(horizontalSizeClass == .compact)
			}
			
			TabSection("Sources") {
				Tab(value: Selection.allSources) {
					NavigationStack {
						SourceAppsView(object: Array(_sources), viewModel: viewModel)
					}
				} label: {
					_tabLabel(.localized("All Repositories"), systemImage: "globe.desk")
				}
				
				ForEach(_sources, id: \.identifier) { source in
					Tab(value: Selection.source(source.objectID)) {
						NavigationStack {
							SourceAppsView(object: [source], viewModel: viewModel)
						}
					} label: {
						_icon(source.name ?? .localized("Unknown"), iconUrl: source.iconURL)
					}
					.swipeActions {
						Button(.localized("Delete"), systemImage: "trash", role: .destructive) {
							Storage.shared.deleteSource(for: source)
						}
					}
				}
			}
			.sectionActions {
				Button(.localized("Add Source"), systemImage: "plus") {
					_isAddingPresenting = true
				}
			}
			.defaultVisibility(.hidden, for: .tabBar)
			.hidden(horizontalSizeClass == .compact)
		}
		.tabViewStyle(.sidebarAdaptable)
		.tabViewCustomization($customization)
		.task {
			await updateManager.checkForUpdatesIfNeeded()
		}
		.onChange(of: _scenePhase) { phase in
			guard phase == .active else { return }
			Task { await updateManager.checkForUpdatesIfNeeded() }
		}
		.sheet(isPresented: $_isAddingPresenting) {
			SourcesAddView()
				.presentationDetents([.medium])
		}
	}
	
	private func _tabLabel(_ title: String, systemImage: String) -> some View {
		Label(title, systemImage: systemImage)
			.environment(\.symbolVariants, _useFilledSymbols ? .fill : .none)
	}
	
	@ViewBuilder
	private func _icon(_ title: String, iconUrl: URL?) -> some View {
		Label {
			Text(title)
		} icon: {
			if let iconURL = iconUrl {
				LazyImage(url: iconURL) { state in
					if let image = state.image {
						image
					} else {
						standardIcon
					}
				}
				.processors([.resize(width: 14), .circle()])
			} else {
				standardIcon
			}
		}
	}

	
	var standardIcon: some View {
		Image(systemName: "app.dashed")
	}
}

