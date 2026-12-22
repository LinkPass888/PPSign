//
//  VersionHistoryView.swift
//  PPSign
//
//  Created by Nagata Asami on 27/7/25.
//

import SwiftUI
import AltSourceKit
import NimbleExtensions

// MARK: - VersionHistoryView
struct VersionHistoryView: View {
	@Environment(\.dismiss) var dismiss
	
    let app: ASRepository.App
    let source: ASRepository
    let versions: [ASRepository.App.Version]
    
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(versions) { version in
                    HStack(alignment: .top, spacing: 12) {
                        AppVersionInfo(
                            version: version.version,
                            date: version.date?.date,
                            description: version.localizedDescription ?? .localized("No release notes available")
                        )

                        if version.downloadURL != nil {
                            Button {
                                NBHaptic.tap()
                                DownloadManager.shared.startDownload(for: app, from: SourcesViewModel.shared.sourceID(for: source), version: version)
                                dismiss()
                            } label: {
                                Label(.localized("Download"), systemImage: "arrow.down.circle")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color(uiColor: .quaternarySystemFill))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.borderless)
                            .fixedSize()
                        }
                    }
                    .padding(.horizontal)
                    .background(Color(.systemBackground))
                    .contextMenu {
                        if let downloadURL = version.downloadURL {
                            Button {
                                DownloadManager.shared.startDownload(for: app, from: SourcesViewModel.shared.sourceID(for: source), version: version)
								dismiss()
                            } label: {
                                Label(version.version, systemImage: "arrow.down")
                            }
                            
                            Button {
                                UIPasteboard.general.string = downloadURL.absoluteString
                            } label: {
                                Label(.localized("Copy Download URL"), systemImage: "doc.on.clipboard")
                            }
                        }
                    }
                    
                    Divider().padding(.horizontal)
                }
            }
            .padding(.top, 8)
        }
    }
}

