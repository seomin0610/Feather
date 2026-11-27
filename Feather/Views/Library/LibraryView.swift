//
//  ContentView.swift
//  Feather
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import CoreData
import NimbleViews

// MARK: - View
struct LibraryView: View {
	@Environment(\.horizontalSizeClass) private var horizontalSizeClass
	@StateObject var downloadManager = DownloadManager.shared
	@StateObject var updateManager = UpdateManager.shared
	@AppStorage(UpdateManager.showAvailableUpdatesKey) private var _showAvailableUpdates: Bool = true

	@State private var _selectedInfoAppPresenting: AnyApp?
	@State private var _selectedSigningAppPresenting: AnyApp?
	@State private var _selectedInstallAppPresenting: AnyApp?
	@State private var _selectedDecryptAppPresenting: AnyApp?
	@State private var _isImportingPresenting = false
	@State private var _isDownloadingPresenting = false
	@State private var _isGitHubPresenting = false
	@State private var _alertDownloadString: String = "" // for _isDownloadingPresenting
	@State private var _pendingSignUpdateUUIDs: [String] = []
	@State private var _pendingFeatherUpdateUUID: String?

	// MARK: Selection State
	@State private var _selectedAppUUIDs: Set<String> = []
	@State private var _editMode: EditMode = .inactive
	
	@State private var _searchText = ""
	@State private var _selectedScope: Scope = .all
	
	
	@Namespace private var _namespace
	
	// horror
	private func filteredAndSortedApps<T>(from apps: FetchedResults<T>) -> [T] where T: NSManagedObject {
		apps.filter {
			_searchText.isEmpty ||
				(($0.value(forKey: "name") as? String)?.localizedCaseInsensitiveContains(_searchText) ?? false)
		}
	}
	
	private var _filteredSignedApps: [Signed] {
		filteredAndSortedApps(from: _signedApps)
	}
	
	private var _filteredImportedApps: [Imported] {
		filteredAndSortedApps(from: _importedApps)
	}
	
	// MARK: Fetch
	@FetchRequest(
		entity: Signed.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \Signed.date, ascending: false)],
		animation: .snappy
	) private var _signedApps: FetchedResults<Signed>
	
	@FetchRequest(
		entity: Imported.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \Imported.date, ascending: false)],
		animation: .snappy
	) private var _importedApps: FetchedResults<Imported>
	
	@FetchRequest(
		entity: AltSource.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \AltSource.name, ascending: true)],
		animation: .snappy
	) private var _sources: FetchedResults<AltSource>
	
	// MARK: Body
	var body: some View {
		_dialogs(_content)
	}

	private var _content: some View {
		NBNavigationView(.localized("Library")) {
			_adaptableList {
				if
					_updateCount > 0,
					_searchText.isEmpty,
					_selectedScope == .all,
					!_editMode.isEditing
				{
					Section {
						if let featherUpdate = updateManager.featherUpdate {
							LibraryUpdateCellView(featherUpdate: featherUpdate)
						}

						if _showAvailableUpdates {
							ForEach(_pendingUpdates) { update in
								LibraryUpdateCellView(update: update, app: _app(for: update))
							}
						}
					} header: {
						HStack(alignment: .center, spacing: 4) {
							Text(_showAvailableUpdates ? .localized("Available Updates") : .localized("Feather Update Available"))
								.fontWeight(.bold)
								.font(.title2)
								.foregroundStyle(.primary)

							Spacer()

							if _updateCount > 1 {
								Button(.localized("Update All")) {
									updateManager.updateAll()
								}
								.font(.subheadline.bold())
								.buttonStyle(.borderless)
							}
						}
						.textCase(nil)
						.offset(y: 2)
					}
					.headerProminence(.increased)
				}

				if
					!_filteredSignedApps.isEmpty,
					_selectedScope == .all || _selectedScope == .signed
				{
					NBSection(
						.localized("Signed"),
						secondary: _filteredSignedApps.count.description
					) {
						ForEach(_filteredSignedApps, id: \.uuid) { app in
							LibraryCellView(
								app: app,
								selectedInfoAppPresenting: $_selectedInfoAppPresenting,
								selectedSigningAppPresenting: $_selectedSigningAppPresenting,
								selectedInstallAppPresenting: $_selectedInstallAppPresenting,
								selectedDecryptAppPresenting: $_selectedDecryptAppPresenting,
								selectedAppUUIDs: $_selectedAppUUIDs
							)
							.compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
							.tag(app.uuid ?? "")
							.compatSelectionDisabled(!_editMode.isEditing)
						}
					}
				}

				if
					!_filteredImportedApps.isEmpty,
					_selectedScope == .all || _selectedScope == .imported
				{
					NBSection(
						.localized("Imported"),
						secondary: _filteredImportedApps.count.description
					) {
						ForEach(_filteredImportedApps, id: \.uuid) { app in
							LibraryCellView(
								app: app,
								selectedInfoAppPresenting: $_selectedInfoAppPresenting,
								selectedSigningAppPresenting: $_selectedSigningAppPresenting,
								selectedInstallAppPresenting: $_selectedInstallAppPresenting,
								selectedDecryptAppPresenting: $_selectedDecryptAppPresenting,
								selectedAppUUIDs: $_selectedAppUUIDs
							)
							.compatMatchedTransitionSource(id: app.uuid ?? "", ns: _namespace)
							.tag(app.uuid ?? "")
							.compatSelectionDisabled(!_editMode.isEditing)
						}
					}
				}
			}
			.searchable(text: $_searchText, placement: .platform())
			.compatSearchScopes($_selectedScope) {
				ForEach(Scope.allCases, id: \.displayName) { scope in
					Text(scope.displayName).tag(scope)
				}
			}
			.scrollDismissesKeyboard(.interactively)
			.overlay {
				_emptyState()
			}
			.refreshable {
				await _checkForUpdates()
			}
			.toolbar {
				if !_hasNoApps || _editMode.isEditing {
					ToolbarItem(placement: .topBarLeading) {
						EditButton()
					}
				}

				if _editMode.isEditing {
					ToolbarItem(placement: .topBarLeading) {
						Button(_isAllSelected ? .localized("Deselect All") : .localized("Select All")) {
							_toggleSelectAll()
						}
						.disabled(_selectableUUIDs.isEmpty)
					}
					ToolbarItem(placement: .topBarTrailing) {
						Menu {
							Section(.localized("This action cannot be undone.")) {
								Button(role: .destructive) {
									_bulkDeleteSelectedApps()
								} label: {
									Label(
										String.localized("Delete %lld Apps", arguments: _selectedAppUUIDs.count),
										systemImage: "trash"
									)
								}
							}
						} label: {
							Image(systemName: "trash")
						}
						.disabled(_selectedAppUUIDs.isEmpty)
						.accessibilityLabel(Text(.localized("Delete")))
					}
				} else {
					NBToolbarMenu(
						systemImage: "plus",
						style: .icon,
						placement: .topBarTrailing
					) {
						_importActions()
					}
				}
			}
			.environment(\.editMode, $_editMode)
			.sheet(item: $_selectedInfoAppPresenting) { app in
				LibraryInfoView(app: app.base)
			}
			.sheet(item: $_selectedInstallAppPresenting) { app in
				InstallPreviewView(app: app.base, isSharing: app.archive)
					.presentationDetents([.height(200)])
					.presentationDragIndicator(.visible)
			}
			.fullScreenCover(item: $_selectedSigningAppPresenting) { app in
				SigningView(app: app.base, signAndInstall: app.signAndInstall, remoteSigning: app.remoteSigning)
					.compatNavigationTransition(id: app.base.uuid ?? "", ns: _namespace)
			}
			.sheet(item: $_selectedDecryptAppPresenting) { app in
				DecryptView(app: app.base)
			}
			.sheet(isPresented: $_isGitHubPresenting) {
				GitHubImportView()
			}
			.sheet(isPresented: $_isImportingPresenting) {
				FileImporterRepresentableView(
					allowedContentTypes:  [.ipa, .tipa],
					allowsMultipleSelection: true,
					onDocumentsPicked: { urls in
						guard !urls.isEmpty else { return }
						
						for url in urls {
							let id = "FeatherManualDownload_\(UUID().uuidString)"
							let dl = downloadManager.startArchive(from: url, id: id)
							try? downloadManager.handlePachageFile(url: url, dl: dl)
						}
					}
				)
				.ignoresSafeArea()
			}
			.onReceive(NotificationCenter.default.publisher(for: Notification.Name("Feather.installApp"))) { notification in
				// the remote CLI names the app it wants, signing just asks for the one it made
				if let uuid = notification.object as? String {
					let app = _signedApps.first { $0.uuid == uuid }.map { $0 as AppInfoPresentable }
						?? _importedApps.first { $0.uuid == uuid }.map { $0 as AppInfoPresentable }
					
					if let app {
						_selectedInstallAppPresenting = AnyApp(base: app)
					}
				} else if let latest = _signedApps.first {
					_selectedInstallAppPresenting = AnyApp(base: latest)
				}
			}
			.onReceive(NotificationCenter.default.publisher(for: Notification.Name("Feather.remoteSigning"))) { notification in
				guard let uuid = notification.object as? String else { return }

				let app = _importedApps.first { $0.uuid == uuid }.map { $0 as AppInfoPresentable }
					?? _signedApps.first { $0.uuid == uuid }.map { $0 as AppInfoPresentable }

				if let app {
					_selectedSigningAppPresenting = AnyApp(base: app, remoteSigning: true)
				}
			}
			.onReceive(NotificationCenter.default.publisher(for: Notification.Name("Feather.signUpdatedApp"))) { notification in
				guard let uuid = notification.object as? String else { return }
				if notification.userInfo?["isFeather"] as? Bool == true {
					_pendingFeatherUpdateUUID = uuid
				} else {
					_pendingSignUpdateUUIDs.append(uuid)
				}
				_presentNextSignUpdate()
			}
			.onChange(of: downloadManager.downloads.count) { _ in
				_presentNextSignUpdate()
			}
			.onChange(of: _selectedSigningAppPresenting?.id) { _ in
				_presentNextSignUpdate()
			}
			.onChange(of: _selectedInstallAppPresenting?.id) { _ in
				_presentNextSignUpdate()
			}
			.onChange(of: _editMode) { mode in
				if mode == .inactive {
					_selectedAppUUIDs.removeAll()
				}
			}
		}
	}
}

// MARK: - Extension: View
extension LibraryView {
	@ViewBuilder
	private func _importActions() -> some View {
		Button(.localized("Import from Files"), systemImage: "folder") {
			_isImportingPresenting = true
		}
		Button(.localized("Import from URL"), systemImage: "globe") {
			_isDownloadingPresenting = true
		}
		Button {
			_isGitHubPresenting = true
		} label: {
			Label {
				Text(.localized("Import from GitHub"))
			} icon: {
				Image("GitHubMark").renderingMode(.template)
			}
		}
	}
}

// MARK: - Extension: Bulk Delete
extension LibraryView {
	private func _bulkDeleteSelectedApps() {
		let selectedApps = _getAllApps().filter { app in
			guard let uuid = app.uuid else { return false }
			return _selectedAppUUIDs.contains(uuid)
		}
		
		for app in selectedApps {
			Storage.shared.deleteApp(for: app)
		}
		
		_selectedAppUUIDs.removeAll()
		_editMode = .inactive
	}

	private var _selectableUUIDs: Set<String> {
		Set(_getAllApps().compactMap(\.uuid))
	}

	private var _isAllSelected: Bool {
		!_selectableUUIDs.isEmpty && _selectableUUIDs.isSubset(of: _selectedAppUUIDs)
	}

	private func _toggleSelectAll() {
		if _isAllSelected {
			_selectedAppUUIDs.subtract(_selectableUUIDs)
		} else {
			_selectedAppUUIDs.formUnion(_selectableUUIDs)
		}
	}

	private var _hasNoApps: Bool {
		_signedApps.isEmpty && _importedApps.isEmpty
	}

	private func _importFromURL() {
		let text = _alertDownloadString.trimmingCharacters(in: .whitespacesAndNewlines)
		_alertDownloadString = ""
		guard
			let url = URL(string: text),
			let scheme = url.scheme?.lowercased(),
			["http", "https"].contains(scheme),
			url.host != nil
		else {
			UIAlertController.showAlertWithOk(
				title: .localized("Import from URL"),
				message: .localized("Enter a full link that starts with https://.")
			)
			return
		}
		_ = downloadManager.startDownload(from: url, id: "FeatherManualDownload_\(UUID().uuidString)")
	}
	
	private func _getAllApps() -> [AppInfoPresentable] {
		var allApps: [AppInfoPresentable] = []
		
		if _selectedScope == .all || _selectedScope == .signed {
			allApps.append(contentsOf: _filteredSignedApps)
		}
		
		if _selectedScope == .all || _selectedScope == .imported {
			allApps.append(contentsOf: _filteredImportedApps)
		}
		
		return allApps
	}

	private var _pendingUpdates: [AppUpdate] {
		let uuids = Set(_signedApps.compactMap(\.uuid) + _importedApps.compactMap(\.uuid))
		return updateManager.pendingUpdates.filter { uuids.contains($0.localUUID) }
	}

	/// Presents signing for downloaded updates one at a time, waiting for any signing or install sheet to close.
	/// Feather's own update waits until every other update has downloaded and installed, since installing it replaces the running app.
	private func _presentNextSignUpdate() {
		// the install sheet appears shortly after signing dismisses, so give it time before checking
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
			guard
				_selectedSigningAppPresenting == nil,
				_selectedInstallAppPresenting == nil
			else {
				return
			}

			let uuid: String
			if !_pendingSignUpdateUUIDs.isEmpty {
				uuid = _pendingSignUpdateUUIDs.removeFirst()
			} else if let featherUUID = _pendingFeatherUpdateUUID, !_isDownloadingAppUpdates {
				uuid = featherUUID
				_pendingFeatherUpdateUUID = nil
			} else {
				return
			}
			let request: NSFetchRequest<Imported> = Imported.fetchRequest()
			request.predicate = NSPredicate(format: "uuid == %@", uuid)
			request.fetchLimit = 1

			guard let app = try? Storage.shared.context.fetch(request).first else {
				_presentNextSignUpdate()
				return
			}

			_selectedSigningAppPresenting = AnyApp(base: app, signAndInstall: true)
		}
	}

	private var _isDownloadingAppUpdates: Bool {
		downloadManager.downloads.contains {
			$0.id.hasPrefix(AppUpdate.downloadIDPrefix) && $0.id != FeatherUpdate.downloadID
		}
	}

	private var _updateCount: Int {
		(_showAvailableUpdates ? _pendingUpdates.count : 0) + (updateManager.featherUpdate == nil ? 0 : 1)
	}

	private func _app(for update: AppUpdate) -> AppInfoPresentable? {
		_importedApps.first { $0.uuid == update.localUUID }
			?? _signedApps.first { $0.uuid == update.localUUID }
	}

	private func _checkForUpdates() async {
		let localApps = _signedApps.map { $0 as AppInfoPresentable } + _importedApps.map { $0 as AppInfoPresentable }
		await updateManager.checkForUpdates(
			sources: Array(_sources),
			localApps: localApps
		)
	}
}

// MARK: - Extension: View (Sort)
extension LibraryView {
	enum Scope: CaseIterable {
		case all
		case signed
		case imported
		
		var displayName: String {
			switch self {
			case .all: return .localized("All")
			case .signed: return .localized("Signed")
			case .imported: return .localized("Imported")
			}
		}
	}
}

extension LibraryView {
	@ViewBuilder
	private func _emptyState() -> some View {
		if
			_filteredSignedApps.isEmpty,
			_filteredImportedApps.isEmpty
		{
			if !_searchText.isEmpty {
				FREmptyStateView<EmptyView>.search
			} else if _hasNoApps {
				FREmptyStateView(
					.localized("No Apps"),
					systemImage: "questionmark.app.fill",
					description: .localized("Get started by importing your first IPA file.")
				) {
					Menu {
						_importActions()
					} label: {
						NBButton(.localized("Import"), style: .text)
					}
				}
			} else {
				FREmptyStateView(
					.localized("No Apps"),
					systemImage: "questionmark.app.fill",
					description: _selectedScope == .signed
						? .localized("Apps you sign will appear here.")
						: .localized("Apps you import will appear here.")
				)
			}
		}
	}
}

extension LibraryView {
	@ViewBuilder
	private func _adaptableList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
		if horizontalSizeClass == .compact {
			List(selection: _editMode.isEditing ? $_selectedAppUUIDs : nil) {
				content()
			}
			.listStyle(.plain)
		} else {
			NBGrid {
				content()
			}
		}
	}
}

extension LibraryView {
	private func _dialogs<Content: View>(_ content: Content) -> some View {
		content
			.alert(.localized("Import from URL"), isPresented: $_isDownloadingPresenting) {
				TextField(.localized("URL"), text: $_alertDownloadString)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
					.keyboardType(.URL)
				Button(.localized("Cancel"), role: .cancel) {
					_alertDownloadString = ""
				}
				Button(.localized("Import")) {
					_importFromURL()
				}
				.disabled(_alertDownloadString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
			}
	}
}
