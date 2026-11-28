//
//  SAPAssetsView.swift
//  Feather
//

import SwiftUI
import NimbleViews

struct SAPAssetsView: View {
    @StateObject private var _downloader = SAPAssetDownloader()
    @State private var _hasCachedAssets = false
    @State private var _cachedSize: Int64 = 0
    @State private var _cacheDate: Date? = nil

    var body: some View {
        NBList(.localized("SAP Assets")) {
            _status()
            _actions()
            _cacheInfo()
        }
        .onAppear {
            _refreshCacheState()
        }
    }
}

extension SAPAssetsView {
    @ViewBuilder
    private func _status() -> some View {
        Section {
            if _downloader.isDownloading {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(_downloader.statusText)
                            .font(.subheadline)
                        Spacer()
                        Text(verbatim: "\(Int(_downloader.progress * 100))%")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: _downloader.progress)
                        .progressViewStyle(.linear)
                }
                .padding(.vertical, 4)
            } else if let error = _downloader.error {
                Label {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
            } else if _hasCachedAssets {
                Label {
                    Text(.localized("Assets downloaded and ready"))
                        .font(.subheadline)
                } icon: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            } else {
                Label {
                    Text(.localized("Assets not downloaded"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "arrow.down.circle")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text(.localized("Status"))
        } footer: {
            Text(.localized("SAP assets are macOS framework binaries needed for App Store authentication. They are downloaded once from Apple's servers and cached locally."))
        }
    }

    @ViewBuilder
    private func _actions() -> some View {
        Section {
            Button {
                Task {
                    do {
                        _ = try await _downloader.downloadAssets()
                        SAPMachineManager.shared.reset()
                        _refreshCacheState()
                    } catch {
                    }
                }
            } label: {
                Label(
                    _downloader.isDownloading
                        ? .localized("Downloading")
                        : _hasCachedAssets
                            ? .localized("Re-download Assets")
                            : .localized("Download Assets"),
                    systemImage: "arrow.down.circle"
                )
            }
            .disabled(_downloader.isDownloading)

            if _hasCachedAssets {
                Button(role: .destructive) {
                    _clearCache()
                } label: {
                    Label(.localized("Clear Cache"), systemImage: "trash")
                }
                .disabled(_downloader.isDownloading)
            }
        }
    }

    @ViewBuilder
    private func _cacheInfo() -> some View {
        if _hasCachedAssets {
            NBSection(.localized("Cache")) {
                HStack {
                    Text(.localized("Size"))
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: _cachedSize, countStyle: .file))
                        .foregroundStyle(.secondary)
                }

                if let date = _cacheDate {
                    HStack {
                        Text(.localized("Downloaded"))
                        Spacer()
                        Text(date, style: .date)
                            .foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text(.localized("Cached assets are stored in the app's cache directory and may be cleared by the system when storage is low."))
            }
        }
    }

    private func _refreshCacheState() {
        _hasCachedAssets = _downloader.hasCachedAssets()
        _cachedSize = SAPAssetDownloader.cachedSize()
        _cacheDate = SAPAssetDownloader.cacheDate()
    }

    private func _clearCache() {
        do {
            try SAPAssetDownloader.clearCache()
            SAPMachineManager.shared.reset()
            _refreshCacheState()
        } catch {
            _downloader.error = error.localizedDescription
        }
    }
}
