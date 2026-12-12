//
//  CrashReportView.swift
//  Feather
//

import SwiftUI
import NimbleViews
import NimbleExtensions

struct CrashReportView: View {
	let report: CrashReport

	var body: some View {
		NBNavigationView(.localized("Crash Report"), displayMode: .inline) {
			Form {
				Section {
					VStack(spacing: 10) {
						Image(systemName: "exclamationmark.triangle.fill")
							.font(.system(size: 44))
							.foregroundStyle(.orange)
						Text(.localized("Feather Closed Unexpectedly"))
							.font(.title3.weight(.semibold))
							.multilineTextAlignment(.center)
						Text(.localized("Feather crashed the last time it was open. Save the crash log or report it on GitHub so it can be fixed."))
							.font(.subheadline)
							.foregroundStyle(.secondary)
							.multilineTextAlignment(.center)
					}
					.frame(maxWidth: .infinity)
					.padding(.vertical, 6)
				}
				.listRowBackground(Color.clear)

				NBSection(.localized("Details")) {
					LabeledContent(.localized("Date"), value: report.date.formatted(date: .abbreviated, time: .shortened))
					if let version = report.version {
						LabeledContent(.localized("Version"), value: version)
					}
					VStack(alignment: .leading, spacing: 4) {
						Text(.localized("Reason"))
						Text(verbatim: report.summary)
							.font(.footnote.monospaced())
							.foregroundStyle(.secondary)
							.lineLimit(6)
							.textSelection(.enabled)
					}
					NavigationLink {
						CrashLogView(report: report)
					} label: {
						Label(.localized("View Log"), systemImage: "doc.text.magnifyingglass")
					}
				}

				NBSection(.localized("Report")) {
					Button {
						UIActivityViewController.show(activityItems: [report.url])
					} label: {
						Label(.localized("Save Log"), systemImage: "square.and.arrow.down")
					}
					Button {
						if let url = CrashReporter.issueURL(for: report) {
							UIApplication.shared.open(url)
						}
					} label: {
						Label {
							Text(.localized("Report on GitHub"))
						} icon: {
							Image("GitHubMark").renderingMode(.template)
						}
					}
				} footer: {
					Text(.localized("Reporting opens a new GitHub issue with the crash log filled in. If the log is too long for the link, attach the saved log file."))
				}

				#if !targetEnvironment(macCatalyst)
				NBSection(.localized("Downgrade")) {
					NavigationLink {
						FeatherDowngradeView()
					} label: {
						Label(.localized("Install an Earlier Version"), systemImage: "clock.arrow.circlepath")
					}
				} footer: {
					Text(.localized("If this version keeps crashing, install an earlier release of Feather."))
				}
				#endif
			}
			.toolbar {
				NBToolbarButton(role: .close)
			}
		}
	}
}

struct CrashLogView: View {
	let report: CrashReport

	var body: some View {
		ScrollView([.vertical, .horizontal]) {
			Text(verbatim: report.text)
				.font(.caption.monospaced())
				.textSelection(.enabled)
				.frame(maxWidth: .infinity, alignment: .leading)
				.padding()
		}
		.navigationTitle(.localized("Crash Log"))
		.navigationBarTitleDisplayMode(.inline)
		.toolbar {
			ToolbarItem(placement: .topBarTrailing) {
				Menu {
					Button(.localized("Copy"), systemImage: "doc.on.doc") {
						UIPasteboard.general.string = report.text
					}
					Button(.localized("Save Log"), systemImage: "square.and.arrow.down") {
						UIActivityViewController.show(activityItems: [report.url])
					}
				} label: {
					Image(systemName: "ellipsis.circle")
				}
			}
		}
	}
}
