//
//  GitHubReleasesView.swift
//  Feather
//

import SwiftUI
import NimbleViews
import NukeUI
import Combine

struct GitHubReleasesView: View {
	let repository: GitHubRepository

	@StateObject private var _downloadManager = DownloadManager.shared
	@ObservedObject private var _store = GitHubSourcesStore.shared
	@AppStorage("Feather.github.showPrereleases") private var _showPrereleases = true

	@State private var _info: GitHubRepositoryInfo?
	@State private var _releases: [GitHubRelease] = []
	@State private var _isLoading = false
	@State private var _error: String?
	@State private var _notesRelease: GitHubRelease?
	@State private var _showAllReleases = false
	@State private var _showsSettingsHint = false
	@State private var _isSettingsPresenting = false
	@State private var _resolvingAssets: Set<Int64> = []

	private var _visibleReleases: [GitHubRelease] {
		_showPrereleases ? _releases : _releases.filter { !$0.prerelease }
	}

	var body: some View {
		List {
			_header

			if let _error {
				Section {
					Label(_error, systemImage: "exclamationmark.triangle.fill")
						.foregroundStyle(.red)
						.textSelection(.enabled)
					Button(.localized("Retry")) {
						Task { await _load(force: true) }
					}
					if _showsSettingsHint {
						Button(.localized("GitHub Settings"), systemImage: "key") {
							_isSettingsPresenting = true
						}
					}
				}
			}

			if _isLoading && _releases.isEmpty {
				Section {
					HStack {
						Spacer()
						ProgressView()
						Spacer()
					}
				}
			}

			let releases = _showAllReleases ? _visibleReleases : Array(_visibleReleases.prefix(5))
			ForEach(Array(releases.enumerated()), id: \.element.id) { index, release in
				_releaseSection(release, isLatest: index == 0)
			}

			if !_showAllReleases, _visibleReleases.count > 5 {
				Section {
					Button(String.localized("Show All Releases (%lld)", arguments: _visibleReleases.count)) {
						withAnimation { _showAllReleases = true }
					}
				}
			}
		}
		.navigationTitle(repository.name)
		.navigationBarTitleDisplayMode(.inline)
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Menu {
					Button {
						_store.toggle(repository)
					} label: {
						_store.contains(repository)
							? Label(.localized("Remove from Sources"), systemImage: "minus.circle")
							: Label(.localized("Add to Sources"), systemImage: "plus.circle")
					}
					Toggle(isOn: $_showPrereleases) {
						Label(.localized("Show Pre-releases"), systemImage: "flask")
					}
					Divider()
					Button(.localized("Open in GitHub"), systemImage: "safari") {
						UIApplication.shared.open(repository.webURL)
					}
					Button(.localized("Copy Link"), systemImage: "doc.on.doc") {
						UIPasteboard.general.string = repository.webURL.absoluteString
					}
				} label: {
					Image(systemName: "ellipsis.circle")
				}
			}
		}
		.refreshable { await _load(force: true) }
		.task { if _releases.isEmpty { await _load(force: false) } }
		.sheet(isPresented: $_isSettingsPresenting, onDismiss: {
			Task { await _load(force: true) }
		}) {
			NavigationStack {
				GitHubSettingsView()
					.toolbar {
						NBToolbarButton(role: .close)
					}
			}
		}
		.sheet(item: $_notesRelease) { release in
			_ReleaseNotesView(release: release, repository: repository)
		}
	}

	@ViewBuilder
	private var _header: some View {
		Section {
			HStack(spacing: 14) {
				LazyImage(url: _info?.owner.avatar_url ?? repository.avatarURL) { state in
					if let image = state.image {
						image.resizable().aspectRatio(contentMode: .fill)
					} else {
						Image("GitHubMark")
							.renderingMode(.template)
							.resizable()
							.padding(12)
							.foregroundStyle(.secondary)
					}
				}
				.frame(width: 56, height: 56)
				.background(Color(.quaternarySystemFill))
				.clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

				VStack(alignment: .leading, spacing: 3) {
					Text(repository.name)
						.font(.headline)
					Text(repository.owner)
						.font(.subheadline)
						.foregroundStyle(.secondary)
					if let stars = _info?.stargazers_count {
						_stat(stars, systemImage: "star.fill")
							.font(.caption)
							.foregroundStyle(.secondary)
					}
				}

				Spacer(minLength: 0)

				Button {
					withAnimation { _store.toggle(repository) }
				} label: {
					Image(systemName: _store.contains(repository) ? "checkmark.circle.fill" : "plus.circle")
						.font(.title2)
				}
				.buttonStyle(.borderless)
				.accessibilityLabel(_store.contains(repository) ? String.localized("Remove from Sources") : String.localized("Add to Sources"))
			}

			if let description = _info?.description, !description.isEmpty {
				Text(description)
					.font(.subheadline)
					.foregroundStyle(.secondary)
			}
		}
	}

	@ViewBuilder
	private func _releaseSection(_ release: GitHubRelease, isLatest: Bool) -> some View {
		Section {
			ForEach(release.ipaAssets) { asset in
				_assetRow(asset, release: release)
			}

			if let body = release.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
				Button {
					_notesRelease = release
				} label: {
					Label(.localized("Release Notes"), systemImage: "doc.text")
						.font(.subheadline)
				}
			}
		} header: {
			HStack(spacing: 6) {
				Text(release.title)
				if isLatest {
					_badge(.localized("Latest"), color: .green)
				}
				if release.prerelease {
					_badge(.localized("Pre-release"), color: .orange)
				}
				Spacer()
				if let date = release.published_at {
					Text(date, format: .dateTime.year().month().day())
				}
			}
		}
	}

	private func _badge(_ text: String, color: Color) -> some View {
		Text(text)
			.font(.caption2.bold())
			.textCase(nil)
			.padding(.horizontal, 6)
			.padding(.vertical, 2)
			.background(color.opacity(0.18), in: Capsule())
			.foregroundStyle(color)
	}

	private func _stat(_ value: Int, systemImage: String) -> some View {
		HStack(spacing: 3) {
			Image(systemName: systemImage)
				.imageScale(.small)
			Text(value.formatted(.number.notation(.compactName)))
		}
	}

	@ViewBuilder
	private func _assetRow(_ asset: GitHubAsset, release: GitHubRelease) -> some View {
		let download = _downloadManager.downloads.first { $0.id == Self._downloadID(for: asset) }

		HStack(spacing: 12) {
			Image(systemName: "shippingbox.fill")
				.foregroundStyle(.tint)
				.font(.title3)

			VStack(alignment: .leading, spacing: 2) {
				Text(asset.name)
					.lineLimit(2)
				HStack(spacing: 8) {
					Text(asset.formattedSize)
					if let count = asset.download_count {
						_stat(count, systemImage: "arrow.down.circle")
					}
				}
				.font(.caption)
				.foregroundStyle(.secondary)
			}

			Spacer(minLength: 8)

			if let download {
				_DownloadProgressView(download: download)
			} else if _resolvingAssets.contains(asset.id) {
				ProgressView()
					.frame(width: 26, height: 26)
					.padding(.trailing, 6)
			} else {
				Button {
					_download(asset, release: release)
				} label: {
					NBButton(.localized("Get"), style: .text)
				}
				.buttonStyle(.borderless)
			}
		}
	}

	private static func _downloadID(for asset: GitHubAsset) -> String {
		"FeatherManualDownload_GitHub_\(asset.id)"
	}

	private func _download(_ asset: GitHubAsset, release: GitHubRelease) {
		UIImpactFeedbackGenerator(style: .light).impactOccurred()
		_resolvingAssets.insert(asset.id)

		Task {
			defer { _resolvingAssets.remove(asset.id) }
			do {
				let url = try await GitHubClient.shared.downloadURL(for: asset)
				_ = _downloadManager.startDownload(
					from: url,
					id: Self._downloadID(for: asset),
					githubOrigin: GitHubAppOrigin(repository: repository, release: release, asset: asset)
				)
			} catch {
				UINotificationFeedbackGenerator().notificationOccurred(.error)
				_setError(error)
			}
		}
	}

	private func _setError(_ error: Error) {
		_error = error.localizedDescription
		switch error as? GitHubError {
		case .rateLimited, .invalidToken, .forbidden, .notFound:
			_showsSettingsHint = true
		default:
			_showsSettingsHint = false
		}
	}

	private func _load(force: Bool) async {
		_isLoading = true
		_error = nil
		_showsSettingsHint = false
		defer { _isLoading = false }

		async let info = try? GitHubClient.shared.info(for: repository, force: force)
		do {
			let releases = try await GitHubClient.shared.releases(for: repository, force: force)
			if releases.isEmpty { throw GitHubError.noInstallableReleases }
			_releases = releases
		} catch {
			_setError(error)
		}
		_info = await info
	}
}

private struct _DownloadProgressView: View {
	let download: Download

	@State private var _progress: Double = 0
	@State private var _cancellable: AnyCancellable?

	var body: some View {
		ZStack {
			Circle()
				.stroke(Color.accentColor.opacity(0.2), lineWidth: 3)
			Circle()
				.trim(from: 0, to: _progress)
				.stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
				.rotationEffect(.degrees(-90))
				.animation(.smooth, value: _progress)
			if _progress < 0.7 {
				Image(systemName: "square.fill")
					.font(.system(size: 8))
					.foregroundStyle(.tint)
			}
		}
		.frame(width: 26, height: 26)
		.padding(.trailing, 6)
		.contentShape(Rectangle())
		.onTapGesture {
			if _progress < 0.7 {
				DownloadManager.shared.cancelDownload(download)
			}
		}
		.onAppear {
			_progress = download.overallProgress
			_cancellable = Publishers.CombineLatest(download.$progress, download.$unpackageProgress)
				.receive(on: DispatchQueue.main)
				.sink { [download] _, _ in _progress = download.overallProgress }
		}
		.onDisappear { _cancellable?.cancel() }
	}
}

private struct _ReleaseNotesView: View {
	let release: GitHubRelease
	let repository: GitHubRepository

	var body: some View {
		NBNavigationView(release.title, displayMode: .inline) {
			ScrollView {
				VStack(alignment: .leading, spacing: 16) {
					HStack(spacing: 8) {
						Label(release.tag_name, systemImage: "tag")
						if let date = release.published_at {
							Label {
								Text(date, format: .dateTime.year().month().day())
							} icon: {
								Image(systemName: "calendar")
							}
						}
					}
					.font(.footnote)
					.foregroundStyle(.secondary)

					MarkdownTextView(release.body ?? "", repository: repository)
						.textSelection(.enabled)
				}
				.padding()
			}
			.toolbar {
				NBToolbarButton(role: .close)
				if let url = release.html_url {
					ToolbarItem(placement: .topBarTrailing) {
						Button {
							UIApplication.shared.open(url)
						} label: {
							Image(systemName: "safari")
						}
					}
				}
			}
		}
		.presentationDetents([.medium, .large])
	}
}
