//
//  TabBarCustomizationView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct TabBarCustomizationView: View {
	@AppStorage(TabEnum.tabBarStorageKey)
	private var _tabBarTabs: String = ""

	@AppStorage(TabEnum.startTabStorageKey)
	private var _startTab: String = ""

	private var _tabs: [TabEnum] { TabEnum.tabs(from: _tabBarTabs) }
	private var _availableTabs: [TabEnum] { TabEnum.allCases.filter { $0.isAvailable && !_tabs.contains($0) } }
	private var _isFull: Bool { _tabs.count >= TabEnum.maxTabCount }

	private var _startTabBinding: Binding<TabEnum> {
		Binding(
			get: { TabEnum.startTab(from: _startTab, in: _tabs) },
			set: { _startTab = $0.rawValue }
		)
	}

	var body: some View {
		NBList(.localized("Tab Bar")) {
			NBSection(.localized("Shown")) {
				ForEach(_tabs, id: \.self) { tab in
					_label(for: tab)
						.deleteDisabled(!tab.isRemovable)
						// shared TabEnum ids make List reuse the non-editable cell for a newly added tab
						.id("shown.\(tab.rawValue)")
				}
				.onMove(perform: _move)
				.onDelete(perform: _delete)
			} footer: {
				Text(.localized("Drag to reorder. Settings can't be removed."))
			}

			if !_availableTabs.isEmpty {
				NBSection(.localized("Available")) {
					ForEach(_availableTabs, id: \.self) { tab in
						Button {
							_add(tab)
						} label: {
							HStack {
								_label(for: tab)
								Spacer()
								Image(systemName: "plus.circle.fill")
									.foregroundStyle(_isFull ? Color.secondary : Color.green)
							}
						}
						.disabled(_isFull)
						.id("available.\(tab.rawValue)")
					}
				} footer: {
					if _isFull {
						Text(.localized("The tab bar can show up to 5 tabs. Remove one to add another."))
					}
				}
			}

			Section {
				Picker(.localized("Start Page"), selection: _startTabBinding) {
					ForEach(_tabs, id: \.self) { tab in
						Text(tab.title).tag(tab)
					}
				}
				.pickerStyle(.menu)
			} footer: {
				Text(.localized("The tab shown when you open the app."))
			}

			Section {
				Button(.localized("Reset to Default")) {
					_tabBarTabs = ""
					_startTab = ""
				}
				.disabled(_tabs == TabEnum.defaultTabs && _startTab.isEmpty)
			}
		}
		.environment(\.editMode, .constant(.active))
	}

	private func _label(for tab: TabEnum) -> some View {
		Label(tab.title, systemImage: tab.icon)
			.foregroundStyle(Color.primary)
	}

	private func _save(_ tabs: [TabEnum]) {
		_tabBarTabs = TabEnum.storageValue(for: tabs)
	}

	private func _move(from source: IndexSet, to destination: Int) {
		var tabs = _tabs
		tabs.move(fromOffsets: source, toOffset: destination)
		_save(tabs)
	}

	private func _delete(at offsets: IndexSet) {
		var tabs = _tabs
		let removable = offsets.filter { tabs[$0].isRemovable }
		tabs.remove(atOffsets: IndexSet(removable))
		_save(tabs)
	}

	private func _add(_ tab: TabEnum) {
		guard !_isFull else { return }
		_save(_tabs + [tab])
	}
}
