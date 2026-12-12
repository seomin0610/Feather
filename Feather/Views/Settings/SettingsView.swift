//
//  SettingsView.swift
//  Feather
//
//  Created by samara on 10.04.2025.
//

import SwiftUI
import NimbleViews
import UIKit
import Darwin
import IDeviceSwift
import OSLog

// MARK: - View
struct SettingsView: View {
	@AppStorage("feather.selectedCert") private var _storedSelectedCert: Int = 0
	@State private var _isExportingLogs = false
	
	// MARK: Fetch
	@FetchRequest(
		entity: CertificatePair.entity(),
		sortDescriptors: [NSSortDescriptor(keyPath: \CertificatePair.date, ascending: false)],
		animation: .snappy
	) private var _certificates: FetchedResults<CertificatePair>
	
	private var selectedCertificate: CertificatePair? {
		guard
			_storedSelectedCert >= 0,
			_storedSelectedCert < _certificates.count
		else {
			return nil
		}
		return _certificates[_storedSelectedCert]
	}
	private let _githubUrl = "https://github.com/seomin0610/Feather"
    
	// MARK: Body
	var body: some View {
		NBNavigationView(.localized("Settings")) {
			Form {
				_feedback()
                
				Section {
					NavigationLink(destination: AppearanceView()) {
						Label(.localized("Appearance"), systemImage: "paintbrush")
					}
				}
                
				NBSection(.localized("Certificates")) {
                    
					if let cert = selectedCertificate {
						CertificatesCellView(cert: cert)
					} else {
						Text(.localized("No Certificate"))
							.font(.footnote)
							.foregroundColor(.disabled())
					}
					NavigationLink(destination: CertificatesView()) {
						Label(.localized("Certificates"), systemImage: "checkmark.seal")
					}
                 
				} footer: {
					Text(.localized("Add and manage certificates used for signing applications."))
				}
                
				NBSection(.localized("Features")) {
					NavigationLink(destination: ConfigurationView()) {
						Label(.localized("Signing Options"), systemImage: "signature")
					}
					NavigationLink(destination: ArchiveView()) {
						Label(.localized("Archive & Compression"), systemImage: "archivebox")
					}
					NavigationLink(destination: InstallationView()) {
						Label(.localized("Installation"), systemImage: "arrow.down.circle")
					}
				} footer: {
					Text(.localized("Configure how apps are installed, their zip compression level, and custom modifications."))
				}

				#if !targetEnvironment(macCatalyst)
				NBSection(.localized("App Store")) {
					NavigationLink(destination: StoreAccessView()) {
						Label(.localized("App Store Download"), systemImage: "arrow.down.app")
					}
				}
				#endif

				_directories()

				NBSection(.localized("Advanced")) {
					NavigationLink(destination: RemoteView()) {
						Label(.localized("Remote CLI"), systemImage: "terminal")
					}
					NavigationLink(destination: BackupRestoreView()) {
						Label(.localized("Backup & Restore"), systemImage: "externaldrive")
					}
					NavigationLink(destination: GitHubSettingsView()) {
						Label {
							Text(.localized("GitHub Token"))
						} icon: {
							Image("GitHubMark").renderingMode(.template)
						}
					}
					Button {
						_exportLogs()
					} label: {
						HStack {
							Label(.localized("Export Logs"), systemImage: "doc.text")
							Spacer()
							if _isExportingLogs {
								ProgressView()
							}
						}
					}
					.disabled(_isExportingLogs)
				}

				Section {
					NavigationLink(destination: ResetView()) {
						Label(.localized("Reset"), systemImage: "trash")
					}
				} footer: {
					Text(.localized("Reset the app's sources, certificates, apps, and general contents."))
				}

				#if DEBUG
				Section {
					Button("Preview Progress Activity", systemImage: "progress.indicator") {
						Task {
							let id = "FeatherDebugPreview"
							LiveTask.start(id, title: "Feather", subtitle: .localized("Signing"), goal: .localized("Signing Complete"))
							for percent in 1...100 {
								try? await Task.sleep(nanoseconds: 100_000_000)
								LiveTask.update(id, progress: Double(percent) / 100, subtitle: .localized("Signing"))
							}
						}
					}
					Button("Preview Download Activity", systemImage: "arrow.down.circle") {
						Task {
							let id = "FeatherDebugPreviewDownload"
							LiveTask.start(
								id,
								title: "Feather.ipa",
								subtitle: .localized("Downloading"),
								goal: .localized("Download Complete"),
								stages: [.localized("Downloading"), .localized("Extracting")]
							)
							for (stage, step) in [String.localized("Downloading"), .localized("Extracting")].enumerated() {
								for percent in 1...100 {
									try? await Task.sleep(nanoseconds: 60_000_000)
									LiveTask.update(id, progress: Double(percent) / 100, subtitle: step, stage: stage)
								}
							}
						}
					}
					Menu {
						Button("Swift Fatal Error", systemImage: "exclamationmark.triangle") {
							CrashReporter.crash(.swift)
						}
						Button("Objective-C Exception", systemImage: "exclamationmark.octagon") {
							CrashReporter.crash(.exception)
						}
						Button("Bad Memory Access", systemImage: "memorychip") {
							CrashReporter.crash(.badAccess)
						}
					} label: {
						Label("Trigger Crash", systemImage: "bolt.trianglebadge.exclamationmark")
					}
				} header: {
					Text(verbatim: "Debug")
				} footer: {
					Text(verbatim: "The previews run a fake signing or download job for about 10 seconds, leave the app to see them. Trigger Crash closes Feather, and the crash report shows on the next launch.")
				}
				#endif
			}
		}
	}
}

// MARK: - View extension
extension SettingsView {
	@ViewBuilder
	private func _feedback() -> some View {
		Section {
			NavigationLink(destination: AboutView()) {
				Label {
					Text(verbatim: .localized("About %@", arguments: Bundle.main.name))
				} icon: {
					FRAppIconView(size: 23)
				}
			}
            
			Button(.localized("Submit Feedback"), systemImage: "exclamationmark.bubble") {
				UIApplication.open(URL(string: "\(_githubUrl)/issues/new/choose")!)
			}
			Button {
				UIApplication.open(_githubUrl)
			} label: {
				Label {
					Text(.localized("GitHub Repository"))
				} icon: {
					Image("GitHubMark").renderingMode(.template)
				}
			}
		} footer: {
			Text(.localized("If any issues occur within the app please report it via the GitHub repository. When submitting an issue, make sure to submit detailed information."))
		}
	}
    
	private func _exportLogs() {
		_isExportingLogs = true
		Task.detached(priority: .userInitiated) {
			let result = Result { try Logger.exportLogs() }
			await MainActor.run {
				_isExportingLogs = false
				switch result {
				case .success(let url):
					UIActivityViewController.show(activityItems: [url])
				case .failure(let error):
					UIAlertController.showAlertWithOk(title: .localized("Export Logs"), message: error.localizedDescription)
				}
			}
		}
	}
    
	@ViewBuilder
	private func _directories() -> some View {
		NBSection(.localized("Misc")) {
			Button(.localized("Open Documents"), systemImage: "folder") {
				UIApplication.open(URL.documentsDirectory.toSharedDocumentsURL()!)
			}
			Button(.localized("Open Archives"), systemImage: "archivebox") {
				UIApplication.open(FileManager.default.archives.toSharedDocumentsURL()!)
			}
			Button(.localized("Open Certificates"), systemImage: "checkmark.seal") {
				UIApplication.open(FileManager.default.certificates.toSharedDocumentsURL()!)
			}
		} footer: {
			Text(.localized("All of the app's files are kept in the Documents folder. Here are quick links to them."))
		}
	}
}
