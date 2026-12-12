//
//  AppStoreVersionPickerView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct AppStoreVersionChoice: Equatable {
	let id: String
	let version: String?
}

struct AppStoreVersionPickerView: View {
	@Environment(\.dismiss) private var dismiss
	@ObservedObject var versionList: AppStoreVersionListViewModel
	@Binding var selection: AppStoreVersionChoice?

	@State private var _searchText = ""
	@State private var _isEnteringId = false
	@State private var _manualId = ""

	var body: some View {
		List {
			switch versionList.state {
			case .idle, .loading:
				HStack(spacing: 10) {
					ProgressView()
					Text(.localized("Loading versions..."))
						.foregroundStyle(.secondary)
				}
			case .failed(let message):
				Section {
					Label(message, systemImage: "xmark.octagon")
						.font(.subheadline)
						.foregroundStyle(.red)
					Button {
						versionList.load(force: true)
					} label: {
						Label(.localized("Retry"), systemImage: "arrow.clockwise")
					}
				}
			case .loaded:
				Section {
					ForEach(_filteredIds, id: \.self) { id in
						_row(id)
					}
				} header: {
					Text(verbatim: .localized("%@ Versions", arguments: "\(versionList.versionIds.count)"))
				}
			}
		}
		.navigationTitle(.localized("Version"))
		.navigationBarTitleDisplayMode(.inline)
		.searchable(text: $_searchText, prompt: Text(.localized("Version or ID")))
		.refreshable {
			await versionList.reload()
		}
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Button {
					_manualId = ""
					_isEnteringId = true
				} label: {
					Image(systemName: "number")
				}
			}
		}
		.alert(.localized("Version ID"), isPresented: $_isEnteringId) {
			TextField(.localized("Version ID"), text: $_manualId)
				.keyboardType(.numberPad)
			Button(.localized("Cancel"), role: .cancel) {}
			Button(.localized("Use")) {
				_useManualId()
			}
		} message: {
			Text(.localized("Enter the App Store version ID of the build you want."))
		}
		.onAppear {
			versionList.load()
		}
	}

	private var _filteredIds: [String] {
		let query = _searchText.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !query.isEmpty else { return versionList.versionIds }
		return versionList.versionIds.filter { id in
			id.contains(query) || (versionList.infos[id]?.version.localizedCaseInsensitiveContains(query) ?? false)
		}
	}

	@ViewBuilder
	private func _row(_ id: String) -> some View {
		let info = versionList.infos[id]
		let isLatest = id == versionList.latestId
		let isSelected = selection.map { $0.id == id } ?? isLatest

		Button {
			selection = isLatest ? nil : AppStoreVersionChoice(id: id, version: info?.version)
			dismiss()
		} label: {
			HStack(spacing: 10) {
				VStack(alignment: .leading, spacing: 3) {
					HStack(spacing: 6) {
						if let info {
							Text(verbatim: info.version)
								.font(.body.weight(.medium))
						} else if versionList.unavailableIds.contains(id) {
							Text(.localized("Unknown Version"))
								.foregroundStyle(.secondary)
						} else {
							Text(verbatim: "00.00.00")
								.redacted(reason: .placeholder)
						}

						if isLatest {
							Text(.localized("Latest"))
								.font(.caption2.weight(.semibold))
								.padding(.horizontal, 6)
								.padding(.vertical, 2)
								.foregroundStyle(Color.accentColor)
								.background(Color.accentColor.opacity(0.15), in: Capsule())
						}
					}

					Text(verbatim: _subtitle(id: id, info: info))
						.font(.caption)
						.foregroundStyle(.secondary)
				}

				Spacer()

				if isSelected {
					Image(systemName: "checkmark")
						.font(.body.weight(.semibold))
						.foregroundStyle(Color.accentColor)
				}
			}
			.foregroundStyle(.primary)
			.contentShape(Rectangle())
		}
		.onAppear {
			versionList.requestInfo(for: id)
		}
		.onDisappear {
			versionList.cancelInfo(for: id)
		}
	}

	private func _subtitle(id: String, info: AppStoreVersionInfo?) -> String {
		var parts = ["ID \(id)"]
		if let date = info?.releaseDate {
			parts.append(date.formatted(date: .abbreviated, time: .omitted))
		}
		if let size = info?.fileSize {
			parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
		}
		return parts.joined(separator: " - ")
	}

	private func _useManualId() {
		let id = _manualId.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }) else { return }
		selection = id == versionList.latestId
			? nil
			: AppStoreVersionChoice(id: id, version: versionList.infos[id]?.version)
		dismiss()
	}
}

@MainActor
final class AppStoreVersionListViewModel: ObservableObject {
	enum State: Equatable {
		case idle
		case loading
		case loaded
		case failed(String)
	}

	@Published private(set) var state: State = .idle
	@Published private(set) var versionIds: [String] = []
	@Published private(set) var latestId: String?
	@Published private(set) var infos: [String: AppStoreVersionInfo]
	@Published private(set) var unavailableIds: Set<String> = []

	let adamId: String
	let storeCountry: String?

	private static let _maxConcurrentLookups = 3

	private let _downloader = AppStoreDownloader()
	private let _sapSession = AppStoreSAPSession()
	private var _loadTask: Task<Void, Never>?
	private var _pending: [String] = []
	private var _inFlight: Set<String> = []
	private var _cacheDirty = false
	private var _accountObserver: NSObjectProtocol?

	init(adamId: String, storeCountry: String? = nil) {
		self.adamId = adamId
		self.storeCountry = storeCountry
		self.infos = Self._loadCache(adamId)
		_accountObserver = NotificationCenter.default.addObserver(
			forName: AppStoreKeychain.didChangeNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			Task { @MainActor in
				self?._accountChanged()
			}
		}
	}

	deinit {
		if let _accountObserver {
			NotificationCenter.default.removeObserver(_accountObserver)
		}
	}

	private func _accountChanged() {
		guard state != .loading else { return }
		_loadTask?.cancel()
		state = .idle
		unavailableIds = []
	}

	func load(force: Bool = false) {
		if !force, state == .loading || state == .loaded { return }

		_loadTask?.cancel()
		state = .loading
		unavailableIds = []
		_loadTask = Task { [weak self] in
			await self?._load()
		}
	}

	func reload() async {
		load(force: true)
		await _loadTask?.value
	}

	func requestInfo(for id: String) {
		guard infos[id] == nil, !unavailableIds.contains(id), !_inFlight.contains(id) else { return }
		_pending.removeAll { $0 == id }
		_pending.append(id)
		_pumpLookups()
	}

	func cancelInfo(for id: String) {
		_pending.removeAll { $0 == id }
	}

	private func _load() async {
		do {
			guard let account = AppStoreKeychain.load() else {
				throw AppStoreDownloadError.purchaseFailed(.localized("Sign in to your Apple ID in Settings first."))
			}
			let history = try await _downloader.versionHistory(
				adamId: adamId,
				storeCountry: storeCountry,
				accountInfo: account,
				sapSession: _sapSession
			)
			try Task.checkCancellation()

			if let latestId = history.latestId, let latest = history.latest, !latest.version.isEmpty {
				infos[latestId] = latest
				_cacheDirty = true
			}
			versionIds = history.versionIds
			latestId = history.latestId
			state = .loaded
			_saveCacheIfIdle()
		} catch is CancellationError {
		} catch {
			guard !Task.isCancelled else { return }
			state = .failed(error.localizedDescription)
		}
	}

	private func _pumpLookups() {
		while _inFlight.count < Self._maxConcurrentLookups, let id = _pending.popLast() {
			_inFlight.insert(id)
			Task { [weak self] in
				await self?._lookup(id)
			}
		}
	}

	private func _lookup(_ id: String) async {
		var info: AppStoreVersionInfo?
		if let account = AppStoreKeychain.load() {
			info = try? await _downloader.versionInfo(
				adamId: adamId,
				versionId: id,
				accountInfo: account,
				sapSession: _sapSession
			)
		}

		_inFlight.remove(id)
		if let info {
			infos[id] = info
			_cacheDirty = true
		} else {
			unavailableIds.insert(id)
		}
		_pumpLookups()
		_saveCacheIfIdle()
	}

	private static func _cacheURL(_ adamId: String) -> URL {
		FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("AppStoreVersions", isDirectory: true)
			.appendingPathComponent("\(adamId).v2.json")
	}

	private static func _loadCache(_ adamId: String) -> [String: AppStoreVersionInfo] {
		guard
			let data = try? Data(contentsOf: _cacheURL(adamId)),
			let infos = try? JSONDecoder().decode([String: AppStoreVersionInfo].self, from: data)
		else { return [:] }
		return infos
	}

	private func _saveCacheIfIdle() {
		guard _cacheDirty, _inFlight.isEmpty, _pending.isEmpty else { return }
		_cacheDirty = false
		let url = Self._cacheURL(adamId)
		guard let data = try? JSONEncoder().encode(infos) else { return }
		try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
		try? data.write(to: url, options: .atomic)
	}
}
